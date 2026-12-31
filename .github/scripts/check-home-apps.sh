#!/usr/bin/env bash
# Fail when an application of the home page cites a section, an authentik group
# or an icon that does not exist: the page would hide it, or show a broken image.
# An application for every account says so with the group `everyone`.
#
# Usage: check-home-apps.sh [ROOT]
set -euo pipefail
cd "${1:-.}"

groups="$(yq -o json -I0 '[.data[] | from_yaml | .entries[]
  | select(.model == "authentik_core.group") | .identifiers.name]' \
  manifests/authentik/authentik/blueprints.yaml | jq -s add)"
files="$(yq -o json '.configMapGenerator[0].files' manifests/media-management/home/kustomization.yaml)"

errors="$(jq -r --argjson groups "$groups" --argjson files "$files" '
  .sections as $sections | .apps[]
  | (select($sections[.section] == null) | "\(.name): no section \(.section)"),
    (select(.icon and (.icon | IN($files[]) | not)) | "\(.name): no icon \(.icon) in kustomization.yaml"),
    (if .groups | length == 0 then "\(.name): no group" else empty end),
    ("\(.name): no authentik group \(.groups[]? | select(IN("everyone", $groups[]) | not))")
' manifests/media-management/home/apps.json)"

if [[ -n "$errors" ]]; then
  while IFS= read -r error; do echo "::error::$error"; done <<< "$errors"
  exit 1
fi
echo "Home page: every section, group and icon exists"
