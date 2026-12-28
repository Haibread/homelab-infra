#!/usr/bin/env bash
# Fail when a route of the `public` Gateway has no login and does not say so.
# A route passes if a SecurityPolicy with `oidc` targets it in its namespace, or
# if it carries the label `basget.io/login: none`.
#
# OPEN_ROUTES lists the routes open on purpose whose chart takes no label.
#
# Usage: check-public-routes.sh DIR...  (raw manifests and rendered charts)
set -euo pipefail

OPEN_ROUTES='["bookjar"]'

mapfile -t files < <(find "$@" -type f -name '*.yaml' | sort)

result="$(yq -o json -I0 'select(.kind != null)' "${files[@]}" | jq -rs --argjson open_routes "$OPEN_ROUTES" '
  def ns: .metadata.namespace // "";
  [.[] | select(.kind == "SecurityPolicy" and .spec.oidc != null)] as $policies
  | [.[] | select(any(.spec.parentRefs?[]?; .name == "public"))] as $routes
  | [$routes[] | . as $route
      | select(.metadata.labels["basget.io/login"] != "none")
      | select(.metadata.name | IN($open_routes[]) | not)
      | select(any($policies[];
          ns == ($route | ns) and (
            any(.spec.targetRefs[]?;
              .kind == $route.kind and .name == $route.metadata.name and .sectionName == null)
            or any(.spec.targetSelectors[]?;
              .kind == $route.kind and .matchExpressions == null and (.matchLabels // {} | length > 0)
              and (.matchLabels | to_entries | all(.value == $route.metadata.labels[.key])))
          )) | not)
      | "\(.kind) \(ns)/\(.metadata.name)"] as $open
  | "\($routes | length)", $open[]
')"
mapfile -t lines <<< "$result"

# Zero means the Gateway was renamed or the manifests are elsewhere, not that
# everything is protected.
if [[ "${lines[0]}" == 0 ]]; then
  echo "::error::no route attached to the public Gateway was found"
  exit 1
fi

for route in "${lines[@]:1}"; do
  echo "::error::$route is on the Internet with no login: target it with a SecurityPolicy that has \`oidc\`, or label it \`basget.io/login: none\` if that is intended"
done
echo "Public routes: ${lines[0]}  Without a login: $((${#lines[@]} - 1))"
((${#lines[@]} == 1))
