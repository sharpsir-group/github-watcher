#!/bin/bash
# Node SSR deploy for HumaticAI-LLC/m1pack.ru (TanStack Start + Nitro node-server)
set -euo pipefail

REPO_KEY="${1:-HumaticAI-LLC/m1pack.ru}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_PATH="/home/digitalpeers/m1pack.ru"
BRANCH="main"
# webhook-server.js exports RELEASES_ROOT (SailGG's) to every deploy script — never inherit it.
RELEASES_ROOT="${M1PACK_RELEASES_ROOT:-/var/www/releases/m1pack.ru}"
LIVE_LINK="$RELEASES_ROOT/live"
case "$(readlink -m "$RELEASES_ROOT")" in
  /var/www/releases/m1pack.ru*) ;;
  *) echo "Refusing RELEASES_ROOT=$RELEASES_ROOT (must be under /var/www/releases/m1pack.ru)" >&2; exit 2 ;;
esac
BUILD_LOG="$SCRIPT_DIR/logs/m1pack_last_build.log"
ENV_FILE="${M1PACK_ENV_FILE:-$LOCAL_PATH/.env.production}"
PORT=3101
PM2_NAME="m1pack.ru"
PM2_APP="$SCRIPT_DIR/ecosystem.m1pack.ru.config.cjs"
KEEP_RELEASES=5

export PATH="/home/digitalpeers/.bun/bin:/opt/node22/bin:${PATH:-/usr/local/bin:/usr/bin:/bin}"
export NITRO_PRESET=node-server
# ~1 GiB RAM host: Node 22 with a hard heap cap inside a cgroup scope, same limits as SailGG.
BUILD_NODE="/opt/node22/bin/node"
BUILD_HEAP_MB=512
BUILD_MEM_MAX="640M"
BUILD_SWAP_MAX="1G"
BUILD_TIMEOUT_SEC=840
export NODE_OPTIONS="--dns-result-order=ipv4first --max-old-space-size=${BUILD_HEAP_MB}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

cleanup_build() {
  systemctl --user stop m1pack-build.scope 2>/dev/null || true
}
trap cleanup_build EXIT INT TERM

restart_app() {
  if command -v fuser >/dev/null 2>&1; then
    fuser -k "${PORT}/tcp" 2>/dev/null || true
    sleep 1
  fi
  pm2 delete "$PM2_NAME" 2>/dev/null || true
  pm2 start "$PM2_APP"
  pm2 save 2>/dev/null || true
}

rollback_to() {
  local prev="$1"
  if [ -z "$prev" ] || [ ! -d "$prev" ]; then
    log "ERROR: rollback target missing ($prev)"
    return 1
  fi
  log "ROLLBACK: $LIVE_LINK -> $prev"
  ln -sfn "$prev" "$LIVE_LINK"
  restart_app
}

http_code() {
  local path="$1"
  curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "http://127.0.0.1:${PORT}${path}" 2>/dev/null || echo "000"
}

wait_http_200() {
  local path="$1" tries="${2:-40}"
  local i code
  for i in $(seq 1 "$tries"); do
    code="$(http_code "$path")"
    if [ "$code" = "200" ]; then return 0; fi
    sleep 1
  done
  return 1
}

mkdir -p "$SCRIPT_DIR/logs" "$RELEASES_ROOT"

# Own lock; the watcher's maxConcurrentDeploys=1 keeps this from overlapping the SailGG build.
LOCK_FILE="$SCRIPT_DIR/logs/m1pack-deploy.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  log "ERROR: another m1pack deploy is already running ($LOCK_FILE)"
  exit 75
fi

MEM_AVAIL_KB="$(awk '/MemAvailable:/ {print $2}' /proc/meminfo)"
SWAP_FREE_KB="$(awk '/SwapFree:/ {print $2}' /proc/meminfo)"
log "$REPO_KEY: MemAvailable ${MEM_AVAIL_KB} kB, SwapFree ${SWAP_FREE_KB} kB (heap ${BUILD_HEAP_MB} MiB, cgroup max ${BUILD_MEM_MAX}, swap cap ${BUILD_SWAP_MAX})"
if [ "${MEM_AVAIL_KB:-0}" -lt 150000 ] && [ "${SWAP_FREE_KB:-0}" -lt 200000 ]; then
  log "ERROR: host too tight for build — retry when memory is free"
  exit 20
fi

if [ ! -d "$LOCAL_PATH/.git" ]; then
  log "ERROR: clone missing at $LOCAL_PATH"
  exit 30
fi

cd "$LOCAL_PATH"
git fetch origin "$BRANCH"
TARGET_SHA="$(git rev-parse "origin/$BRANCH")"
git reset --hard "$TARGET_SHA"
log "Pinned $TARGET_SHA"

if [ -f "$ENV_FILE" ]; then
  set -a
  # shellcheck source=/dev/null
  source "$ENV_FILE"
  set +a
fi

log "Installing dependencies (bun)..."
bun install --frozen-lockfile 2>/dev/null || bun install

log "Building with $BUILD_NODE (NITRO_PRESET=node-server, timeout ${BUILD_TIMEOUT_SEC}s)..."
rm -rf .output
if ! systemctl --user is-system-running >/dev/null 2>&1; then
  log "ERROR: user systemd bus unavailable (run: sudo loginctl enable-linger $USER)"
  exit 11
fi
systemctl --user stop m1pack-build.scope 2>/dev/null || true
if ! systemd-run --user --scope --unit=m1pack-build \
  -p "MemoryMax=${BUILD_MEM_MAX}" \
  -p "MemorySwapMax=${BUILD_SWAP_MAX}" \
  -p "RuntimeMaxSec=900" \
  --working-directory="$LOCAL_PATH" \
  -- bash -c 'exec 9>&-; exec timeout -k 20s "$1" "$2" --max-old-space-size="$3" ./node_modules/vite/bin/vite.js build' \
  bash "$BUILD_TIMEOUT_SEC" "$BUILD_NODE" "$BUILD_HEAP_MB" \
  >"$BUILD_LOG" 2>&1; then
  log "ERROR: build failed (see $BUILD_LOG)"
  tail -30 "$BUILD_LOG"
  exit 10
fi

if [ ! -f ".output/server/index.mjs" ]; then
  log "ERROR: missing .output/server/index.mjs"
  exit 10
fi

SHORT_SHA="$(echo "$TARGET_SHA" | cut -c1-12)"
NEW_RELEASE="$RELEASES_ROOT/$SHORT_SHA"
rm -rf "$NEW_RELEASE"
mkdir -p "$NEW_RELEASE"
cp -a .output/. "$NEW_RELEASE/"
echo "deploy=$TARGET_SHA $(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$NEW_RELEASE/DEPLOY_STAMP"

PREV_RELEASE=""
if [ -L "$LIVE_LINK" ]; then
  PREV_RELEASE="$(readlink -f "$LIVE_LINK" 2>/dev/null || true)"
fi

ln -sfn "$NEW_RELEASE" "$LIVE_LINK.new.$$"
mv -T "$LIVE_LINK.new.$$" "$LIVE_LINK"
log "Live symlink: $LIVE_LINK -> $NEW_RELEASE"

restart_app

CURRENT="$(readlink -f "$LIVE_LINK" 2>/dev/null || true)"
ls -1dt "$RELEASES_ROOT"/*/ 2>/dev/null | tail -n +$((KEEP_RELEASES + 1)) | while read -r d; do
  real="$(readlink -f "$d" 2>/dev/null || echo "$d")"
  if [ -n "$CURRENT" ] && [ "$real" = "$CURRENT" ]; then continue; fi
  rm -rf "$d"
done

fail_health() {
  log "ERROR: $1"
  if [ -n "$PREV_RELEASE" ] && [ "$PREV_RELEASE" != "$NEW_RELEASE" ]; then
    rollback_to "$PREV_RELEASE" || true
  fi
  exit 20
}

if command -v curl &>/dev/null; then
  wait_http_200 "/" 40 || fail_health "app did not return 200 on / within 40s after restart"
  code_home="$(http_code /)"
  code_sm="$(http_code /sitemap.xml)"
  log "Health: GET / -> HTTP $code_home, GET /sitemap.xml -> HTTP $code_sm"
  if [ "$code_home" != "200" ] || [ "$code_sm" != "200" ]; then
    fail_health "health check failed (need 200 on / and /sitemap.xml)"
  fi
  if ! curl -sS --max-time 15 "http://127.0.0.1:${PORT}/sitemap.xml" | grep -q '<loc>https://m1pack-sibir.ru/'; then
    fail_health "sitemap does not use https://m1pack-sibir.ru URLs"
  fi
fi

log "SUCCESS m1pack.ru $SHORT_SHA"
exit 0
