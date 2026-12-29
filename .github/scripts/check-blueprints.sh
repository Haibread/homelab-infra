#!/usr/bin/env bash
# Fail when a blueprint of authentik reads a variable that its worker does not
# have, which leaves the whole blueprint in error, or when an application has no
# group binding, which opens it to every user.
#
# Usage: check-blueprints.sh BLUEPRINTS RENDERED
#   BLUEPRINTS  the ConfigMap that holds the blueprints
#   RENDERED    the rendered chart of authentik
set -euo pipefail

# Slugs of the applications that are open to every user on purpose.
OPEN_APPLICATIONS=(home)

blueprints="$1"
rendered="$2"
failed=0

mapfile -t used < <(yq -N '.data[] | from_yaml | .. | select(tag == "!Env" and kind == "scalar")' "$blueprints" | sort -u)
mapfile -t provided < <(yq -N 'select(.kind == "Deployment" and .metadata.name == "authentik-worker")
  | .spec.template.spec.containers[].env[].name' "$rendered" | sort -u)

# Zero means that the manifests moved, not that everything is right.
if ((${#used[@]} == 0 || ${#provided[@]} == 0)); then
  echo "::error::no \`!Env\` in $blueprints, or no worker in $rendered"
  exit 1
fi

while IFS= read -r name; do
  echo "::error::a blueprint reads $name, which is not in \`worker.env\`"
  failed=1
done < <(comm -23 <(printf '%s\n' "${used[@]}") <(printf '%s\n' "${provided[@]}"))

result="$(yq -N -o json -I0 '.data[] | from_yaml | .entries' "$blueprints" | jq -rs --args '
  add | map(select(.state != "absent"))
  | [.[] | select(.model == "authentik_policies.policybinding") | (.identifiers + .attrs)
      | select(.group != null and .enabled != false and .negate != true) | .target] as $bound
  | [.[] | select(.model == "authentik_core.application")] as $applications
  | "\($applications | length)",
    ($applications[]
      | select(.id == null or (.id | IN($bound[]) | not))
      | .identifiers.slug
      | select(IN($ARGS.positional[]) | not))
' "${OPEN_APPLICATIONS[@]}")"
mapfile -t lines <<< "$result"

if [[ "${lines[0]}" == 0 ]]; then
  echo "::error::no application was found in $blueprints"
  exit 1
fi

for slug in "${lines[@]:1}"; do
  echo "::error::the application $slug has no group binding, so every user can open it: bind it to a group, or add it to OPEN_APPLICATIONS in ${BASH_SOURCE[0]} if that is intended"
  failed=1
done

echo "Variables: ${#used[@]}  Applications: ${lines[0]}"
exit "$failed"
