#!/usr/bin/env bash
# Fail when a route of the `public` Gateway is not covered by exactly one
# SecurityPolicy of its namespace: one with `oidc`, or, if the route carries the
# label `basget.io/login: none`, one that allows everyone. With a second one,
# Envoy Gateway keeps the oldest or the most specific, which may have no login.
#
# Also fail when the authentik client of a login does not list the callback of a
# route: authentik would refuse the login.
#
# Usage: check-public-routes.sh DIR...  (built manifests and rendered charts)
set -euo pipefail

mapfile -t files < <(find "$@" -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) | sort)

blueprints="$(yq -o json -I0 'select(tag == "!!map") | select(.kind == "ConfigMap") | .data[] | select(test("redirect_uris")) | from_yaml' "${files[@]}")"

result="$(yq -o json -I0 'select(tag == "!!map") | select(.kind != null)' "${files[@]}" | jq -rs --slurpfile blueprints <(echo "$blueprints") '
  def ns: .metadata.namespace // "";
  def refs: .spec.targetRef // empty, .spec.targetRefs[]?;
  # A selector with matchExpressions counts as a match, being too much to evaluate.
  def targets($route): ns == ($route | ns) and (
    any(refs; .kind == $route.kind and .name == $route.metadata.name)
    or any(.spec.targetSelectors[]?;
      .kind == $route.kind
      and (.matchLabels // {} | to_entries | all(.value == $route.metadata.labels[.key]))));
  def partial: any(refs; .sectionName != null) or any(.spec.targetSelectors[]?; .matchExpressions != null);

  ([$blueprints[].entries[]?.attrs | select(.redirect_uris != null)
    | {key: .client_id, value: [.redirect_uris[].url]}] | from_entries) as $callbacks
  | [.[] | select(.kind == "SecurityPolicy")] as $policies
  | [.[] | select(any(.spec.parentRefs?[]?; .name == "public"))] as $routes
  | "\($routes | length)",
    ($routes[] | . as $route
      | [$policies[] | select(targets($route))] as $own
      | (.metadata.labels["basget.io/login"] == "none") as $open
      # The default deny does not cover port 80, which only redirects.
      | all(.spec.parentRefs[] | select(.name == "public"); .sectionName == "http") as $redirect
      | (if $open and $redirect and $own == [] then empty
         elif $own == [] and $open then
           "is open on purpose, but no SecurityPolicy of its namespace allows it: the Gateway answers 403. Add one to public-access.yaml"
         elif $own == [] then
           "has no login: target it with a SecurityPolicy that has `oidc`, or label it `basget.io/login: none` if that is intended"
         elif ($own | length) > 1 or ($own[0] | partial) then
           "needs a single SecurityPolicy, on the whole route, instead of: \($own | map(.metadata.name) | join(", "))"
         elif $open and ($own[0].spec | .oidc != null or .authorization.defaultAction != "Allow") then
           "is labelled `basget.io/login: none`, but SecurityPolicy \($own[0].metadata.name) does not simply allow it"
         elif $open then empty
         elif $own[0].spec.oidc == null then
           "has no login: SecurityPolicy \($own[0].metadata.name) has no `oidc`"
         else
           $own[0].spec.oidc as $oidc
           | (.spec.hostnames // [])[]
           | ($oidc.redirectURL // "https://\(.)/oauth2/callback")
           | select(IN($callbacks[$oidc.clientID // ""][]?) | not)
           | "logs in with the authentik client \($oidc.clientID), whose redirect_uris do not list \(.)"
         end)
      | "\($route.kind) \($route | ns)/\($route.metadata.name) \(.)")
')"
mapfile -t lines <<< "$result"

# Zero means the Gateway was renamed or the manifests are elsewhere, not that
# everything is protected.
if [[ "${lines[0]}" == 0 ]]; then
  echo "::error::no route attached to the public Gateway was found"
  exit 1
fi

for problem in "${lines[@]:1}"; do
  echo "::error::$problem"
done
echo "Public routes: ${lines[0]}  Problems: $((${#lines[@]} - 1))"
((${#lines[@]} == 1))
