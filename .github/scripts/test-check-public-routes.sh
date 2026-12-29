#!/usr/bin/env bash
set -euo pipefail

CHECK="$(dirname "${BASH_SOURCE[0]}")/check-public-routes.sh"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
failed=0

# expect NAME pass|MESSAGE, with the manifests on stdin. MESSAGE is a part of the
# expected error.
expect() {
  local dir="$WORKDIR/$1" got=pass
  mkdir -p "$dir"
  cat > "$dir/case.yaml"
  bash "$CHECK" "$dir" > "$dir/output" 2>&1 || got=fail
  if [[ "$2" == pass && "$got" == pass ]] || { [[ "$2" != pass && "$got" == fail ]] && grep -qF -- "$2" "$dir/output"; }; then
    return
  fi
  echo "FAIL $1: expected $2, got $got"
  cat "$dir/output"
  failed=1
}

# route NAME NAMESPACE LOGIN [GATEWAY] [LISTENER]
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
      sectionName: ${5:-https}
  hostnames:
    - $1.basget.io
EOF
}

# policy NAMESPACE NAME SPEC
policy() {
  printf -- '---\nkind: SecurityPolicy\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n%s\n' "$2" "$1" "$3"
}

# client CALLBACK, the blueprint of the authentik client "apps"
client() {
  cat << EOF
---
kind: ConfigMap
metadata:
  name: blueprints
data:
  apps.yaml: |
    entries:
      - model: authentik_providers_oauth2.oauth2provider
        attrs:
          client_id: apps
          client_secret: !Env SECRET
          redirect_uris:
            - matching_mode: strict
              url: $1
EOF
}

ALLOW='  authorization:
    defaultAction: Allow
  targetSelectors:
    - kind: HTTPRoute
      matchLabels:
        basget.io/login: none'
BY_LABEL='  oidc:
    clientID: apps
  targetSelectors:
    - kind: HTTPRoute
      matchLabels:
        basget.io/login: admins'
BY_NAME='  oidc:
    clientID: apps
    redirectURL: https://app.basget.io/custom
  targetRefs:
    - kind: HTTPRoute
      name: app'
NO_OIDC='  cors: {}
  targetRefs:
    - kind: HTTPRoute
      name: app'
ONE_RULE="$NO_OIDC
      sectionName: main"
CALLBACK=https://app.basget.io/oauth2/callback

{ route app web admins; policy web login "$BY_LABEL"; client "$CALLBACK"; } | expect selected-by-label pass
{ route app web other; policy web login "$BY_NAME"; client https://app.basget.io/custom; } | expect targeted-by-name pass
{ route app web none; policy web open "$ALLOW"; } | expect declared-open pass
{ route app web none; policy web open "$ALLOW"; route internal web other homelab; } | expect other-gateway-ignored pass
route redirect gateway none public http | expect redirect-listener pass
route app web admins | expect no-policy "app has no login: target it"
{ route app web admins; policy elsewhere login "$BY_LABEL"; client "$CALLBACK"; } | expect policy-in-another-namespace "app has no login: target it"
{ route app web typo; policy web login "$BY_LABEL"; client "$CALLBACK"; } | expect label-mismatch "app has no login: target it"
{ route app web other; policy web cors "$NO_OIDC"; } | expect policy-without-oidc "has no \`oidc\`"
{ route app web none; policy web open "$ALLOW"; route forgotten web other; } | expect one-open-among-others "forgotten has no login"
route app web none homelab | expect no-public-route "no route attached"
{ route app web admins; policy web login "$BY_LABEL"; client "$CALLBACK"; policy web cors "$ONE_RULE"; } | expect login-replaced-on-one-rule "needs a single SecurityPolicy"
{ route app web admins; policy web cors "$NO_OIDC"; policy web login "$BY_LABEL"; client "$CALLBACK"; } | expect login-in-conflict "needs a single SecurityPolicy"
mkdir "$WORKDIR/yml-file"
route forgotten web other > "$WORKDIR/yml-file/forgotten.yml"
{ route app web none; policy web open "$ALLOW"; } | expect yml-file "forgotten has no login"
{ route app web none; policy web open "$ALLOW"; policy web login "$BY_NAME"; } | expect open-and-login "needs a single SecurityPolicy"
route app web none | expect open-without-allow-policy "is open on purpose, but"
{ route app web none; policy elsewhere open "$ALLOW"; } | expect allow-policy-in-another-namespace "is open on purpose, but"
{ route app web admins; policy web login "$BY_LABEL"; client https://other.basget.io/oauth2/callback; } | expect callback-missing "do not list https://app.basget.io/oauth2/callback"
{ route app web admins; policy web login "$BY_LABEL"; } | expect client-missing "do not list https://app.basget.io/oauth2/callback"

((failed == 0)) && echo "all cases pass"
exit "$failed"
