#!/bin/sh
# Host watcher config never enters git.
# Allowed: config.example.json
# Rejected: config.json, config.json.*, config.<host>.json
set -eu

is_forbidden() {
  base=${1##*/}
  case "$base" in
    config.example.json) return 1 ;;
    config.json|config.json.*|config.*.json) return 0 ;;
    *) return 1 ;;
  esac
}

found=""
note() {
  if is_forbidden "$1"; then
    found="${found}
  $1"
  fi
}

scan() {
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    note "$path"
  done <<EOF
$1
EOF
}

mode=${1:-pre-commit}
case "$mode" in
  pre-commit)
    scan "$(git diff --cached --name-only --diff-filter=ACMRT)"
    ;;
  pre-push)
    while read -r _local_ref local_sha _remote_ref remote_sha; do
      [ -n "${local_sha:-}" ] || continue
      case "$local_sha" in
        0000000000000000000000000000000000000000) continue ;;
      esac
      case "$remote_sha" in
        0000000000000000000000000000000000000000)
          scan "$(git ls-tree -r --name-only "$local_sha")"
          ;;
        *)
          scan "$(git diff --name-only --diff-filter=ACMRT "$remote_sha" "$local_sha")"
          ;;
      esac
    done
    ;;
  *)
    echo "usage: $0 pre-commit|pre-push" >&2
    exit 2
    ;;
esac

if [ -n "$found" ]; then
  echo "github-watcher: refusing to commit or push host config.$found" >&2
  echo "config.json and config.<host>.json stay on this machine." >&2
  echo "config.example.json is the only config file that may be committed." >&2
  exit 1
fi
exit 0
