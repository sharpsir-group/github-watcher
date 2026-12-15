#!/bin/sh
# Point this clone's git hooks at hooks/forbid-host-config.sh.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
hooks="$root/.git/hooks"
mkdir -p "$hooks"
for name in pre-commit pre-push; do
  cat > "$hooks/$name" <<EOF
#!/bin/sh
root=\$(git rev-parse --show-toplevel)
exec "\$root/hooks/forbid-host-config.sh" $name
EOF
  chmod 755 "$hooks/$name"
done
echo "Installed $hooks/pre-commit and $hooks/pre-push"
