#!/usr/bin/env bash
set -euo pipefail

CHECK="$(dirname "${BASH_SOURCE[0]}")/check-home-apps.sh"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR"/manifests/{authentik/authentik,media-management/home}
cat > "$WORKDIR/manifests/authentik/authentik/blueprints.yaml" << 'EOF'
data:
  a.yaml: |
    entries:
      - model: authentik_core.group
        identifiers:
          name: friends
  b.yaml: |
    entries:
      - model: authentik_core.application
        identifiers:
          name: not-a-group
        attrs:
          provider: !KeyOf provider
EOF
cat > "$WORKDIR/manifests/media-management/home/kustomization.yaml" << 'EOF'
configMapGenerator:
- files:
  - app.svg
EOF
failed=0

# expect NAME pass|fail APP, the app being JSON
expect() {
  local got=pass
  echo "{\"sections\": {\"main\": {}}, \"apps\": [$3]}" > "$WORKDIR/manifests/media-management/home/apps.json"
  bash "$CHECK" "$WORKDIR" > "$WORKDIR/output" 2>&1 || got=fail
  if [[ "$got" != "$2" ]] || { [[ "$2" == fail ]] && ! grep -q '^::error::app: no ' "$WORKDIR/output"; }; then
    echo "FAIL $1: expected $2, got $got"
    cat "$WORKDIR/output"
    failed=1
  fi
}

expect valid pass '{"name": "app", "section": "main", "icon": "app.svg", "groups": ["friends"]}'
expect no-icon pass '{"name": "app", "section": "main", "groups": ["friends"]}'
expect unknown-icon fail '{"name": "app", "section": "main", "icon": "other.svg", "groups": ["friends"]}'
expect unknown-section fail '{"name": "app", "section": "other", "groups": ["friends"]}'
expect unknown-group fail '{"name": "app", "section": "main", "groups": ["friends", "not-a-group"]}'
expect everyone pass '{"name": "app", "section": "main", "groups": ["everyone"]}'
expect missing-groups fail '{"name": "app", "section": "main"}'
expect empty-groups fail '{"name": "app", "section": "main", "groups": []}'

((failed == 0)) && echo "all cases pass"
exit "$failed"
