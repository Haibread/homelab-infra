#!/usr/bin/env bash
set -euo pipefail

CHECK="$(dirname "${BASH_SOURCE[0]}")/check-blueprints.sh"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
failed=0

cat > "$WORKDIR/rendered.yaml" << 'EOF'
kind: Deployment
metadata:
  name: authentik-server
spec:
  template:
    spec:
      containers:
        - env:
            - name: SERVER_ONLY
---
kind: Deployment
metadata:
  name: authentik-worker
spec:
  template:
    spec:
      containers:
        - env:
            - name: APP_SECRET
EOF

# expect NAME pass|fail, with the entries of a blueprint on stdin
expect() {
  local dir="$WORKDIR/$1" got=pass
  mkdir "$dir"
  { printf 'kind: ConfigMap\ndata:\n  test.yaml: |\n    entries:\n'; sed 's/^/      /'; } > "$dir/blueprints.yaml"
  bash "$CHECK" "$dir/blueprints.yaml" "$WORKDIR/rendered.yaml" > "$dir/output" 2>&1 || got=fail
  if [[ "$got" != "$2" ]]; then
    echo "FAIL $1: expected $2, got $got"
    cat "$dir/output"
    failed=1
  fi
}

# provider VARIABLE
provider() {
  printf -- '- model: authentik_providers_oauth2.oauth2provider\n  attrs:\n    client_secret: !Env %s\n' "$1"
}

# application SLUG [STATE]
application() {
  printf -- '- model: authentik_core.application\n  id: %s-application\n  state: %s\n  identifiers:\n    slug: %s\n' "$1" "${2:-present}" "$1"
}

# binding SLUG KEY VALUE [ATTRIBUTE]
binding() {
  printf -- '- model: authentik_policies.policybinding\n  identifiers:\n    order: 0\n    target: !KeyOf %s-application\n    %s: %s\n  attrs:\n    %s\n' "$1" "$2" "$3" "${4:-enabled: true}"
}

{ provider APP_SECRET; application app; binding app group '!KeyOf users'; } | expect complete pass
{ provider MISSING; application app; binding app group '!KeyOf users'; } | expect missing-variable fail
{ provider SERVER_ONLY; application app; binding app group '!KeyOf users'; } | expect variable-of-the-server fail
{ provider '[MISSING, default]'; provider APP_SECRET; application app; binding app group '!KeyOf users'; } | expect variable-with-a-default pass
{ provider APP_SECRET; application app; } | expect no-binding fail
{ provider APP_SECRET; application app; binding other group '!KeyOf users'; } | expect binding-of-another fail
{ provider APP_SECRET; application app; binding app policy '!KeyOf policy'; } | expect binding-without-a-group fail
{ provider APP_SECRET; application app; binding app group '!KeyOf users' 'enabled: false'; } | expect disabled-binding fail
{ provider APP_SECRET; application app; binding app group '!KeyOf users' 'negate: true'; } | expect negated-binding fail
{ provider APP_SECRET; application home; } | expect open-on-purpose pass
{ provider APP_SECRET; application app; binding app group '!KeyOf users'; application old absent; } | expect removed-application pass
provider APP_SECRET | expect no-application fail

((failed == 0)) && echo "all cases pass"
exit "$failed"
