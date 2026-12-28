#!/usr/bin/env bash
set -euo pipefail

CHECK="$(dirname "${BASH_SOURCE[0]}")/check-public-routes.sh"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
failed=0

# expect NAME pass|fail, with the manifests on stdin
expect() {
  local dir="$WORKDIR/$1" got=pass
  mkdir "$dir"
  cat > "$dir/case.yaml"
  bash "$CHECK" "$dir" > "$dir/output" 2>&1 || got=fail
  if [[ "$got" != "$2" ]]; then
    echo "FAIL $1: expected $2, got $got"
    cat "$dir/output"
    failed=1
  fi
}

# route NAME NAMESPACE LOGIN [GATEWAY]
route() {
  cat << EOF
---
kind: HTTPRoute
metadata:
  name: $1
  namespace: $2
  labels:
    basget.io/login: $3
spec:
  parentRefs:
    - name: ${4:-public}
EOF
}

# policy NAMESPACE TARGET, the target being the body of the spec
policy() {
  printf -- '---\nkind: SecurityPolicy\nmetadata:\n  name: login\n  namespace: %s\nspec:\n%s\n' "$1" "$2"
}

BY_LABEL='  oidc: {}
  targetSelectors:
    - kind: HTTPRoute
      matchLabels:
        basget.io/login: admins'
BY_NAME='  oidc: {}
  targetRefs:
    - kind: HTTPRoute
      name: app'
NO_OIDC='  extAuth: {}
  targetRefs:
    - kind: HTTPRoute
      name: app'

{ route app web admins; policy web "$BY_LABEL"; } | expect selected-by-label pass
{ route app web other; policy web "$BY_NAME"; } | expect targeted-by-name pass
route app web none | expect declared-open pass
route bookjar web other | expect listed-as-open pass
{ route app web none; route internal web other homelab; } | expect other-gateway-ignored pass
route app web admins | expect no-policy fail
{ route app web admins; policy elsewhere "$BY_LABEL"; } | expect policy-in-another-namespace fail
{ route app web typo; policy web "$BY_LABEL"; } | expect label-mismatch fail
{ route app web other; policy web "$NO_OIDC"; } | expect policy-without-oidc fail
{ route app web none; route forgotten web other; } | expect one-open-among-others fail
route app web none homelab | expect no-public-route fail

((failed == 0)) && echo "all cases pass"
exit "$failed"
