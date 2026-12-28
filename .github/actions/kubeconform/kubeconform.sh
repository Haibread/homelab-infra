#!/usr/bin/env bash
# Installed as `kubeconform` by the composite action next to it: caches schemas
# on disk and runs again when a download fails. Takes files, not stdin, which a
# second attempt could not read again.
set -uo pipefail

# Groups served by the default schema location. Any other group is looked up in
# the CRDs catalog first: kubeconform does not cache a 404, so each miss goes
# over the network on every run.
builtin_groups='"v1" "admissionregistration.k8s.io" "apiextensions.k8s.io" "apiregistration.k8s.io" "apps" "authentication.k8s.io" "authorization.k8s.io" "autoscaling" "batch" "certificates.k8s.io" "coordination.k8s.io" "discovery.k8s.io" "events.k8s.io" "flowcontrol.apiserver.k8s.io" "networking.k8s.io" "node.k8s.io" "policy" "rbac.authorization.k8s.io" "resource.k8s.io" "scheduling.k8s.io" "storage.k8s.io"'
default='yannh/kubernetes-json-schema/master/{{ .NormalizedKubernetesVersion }}-standalone{{ .StrictSuffix }}/{{ .ResourceKind }}{{ .KindSuffix }}'
catalog='datreeio/CRDs-catalog/main/{{ .Group }}/{{ .ResourceKind }}_{{ .ResourceAPIVersion }}'
# ".json" has to stay outside the condition: kubeconform appends its own path to
# a location that does not end with it.
first="https://raw.githubusercontent.com/{{ if eq .Group ${builtin_groups} }}${default}{{ else }}${catalog}{{ end }}.json"

log="$(mktemp)"
trap 'rm -f "$log"' EXIT
cached="$(find "$KUBECONFORM_CACHE" -type f | wc -l)"

for attempt in 1 2 3; do
  "$KUBECONFORM_BIN" -cache "$KUBECONFORM_CACHE" -schema-location "$first" "$@" 2>&1 | tee "$log"
  status="${PIPESTATUS[0]}"
  # An invalid manifest stays invalid on the next attempt, so retrying cannot
  # turn a real failure into a success.
  if ((status == 0 || attempt == 3)) ||
    ! grep -qE 'failed downloading schema|error while downloading schema|failed parsing schema from' "$log"; then
    break
  fi
  echo "::warning::schema download failed, retrying"
  sleep $((attempt * 15))
done

echo "Schema cache: $cached before, $(($(find "$KUBECONFORM_CACHE" -type f | wc -l) - cached)) downloaded"
exit "$status"
