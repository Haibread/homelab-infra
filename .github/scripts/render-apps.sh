#!/usr/bin/env bash
# Render every ArgoCD Application under applications/ via `helm template`
# using the repo's value files, then pipe the result into kubeconform.
#
# Assumes the three-source ArgoCD pattern documented in CLAUDE.md:
#   source[0] -> Helm chart (repoURL + chart + targetRevision + valueFiles)
#   source[1] -> this repo, ref: values  (local value files)
#   source[2] -> this repo, path: manifests/{ns}/{app}  (Kustomize overlay)
#
# An ApplicationSet is first expanded into the Applications it generates. Only
# a single list generator is supported; anything else fails.
#
# RENDER_DIR keeps the rendered manifests there, for the checks that follow.
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"

# Kept out of a ${VAR:-default} expansion on purpose: the Go template braces
# in the URL would terminate the parameter expansion early and silently hand
# kubeconform a truncated schema location.
CRD_SCHEMA="${KUBECONFORM_CRD_SCHEMA:-}"
if [[ -z "$CRD_SCHEMA" ]]; then
  CRD_SCHEMA='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{ .Group }}/{{ .ResourceKind }}_{{ .ResourceAPIVersion }}.json'
fi
SCHEMA_LOCATIONS=("default" "$CRD_SCHEMA")

# Argo CD gives Helm the API versions of the cluster, and some charts choose what
# they render from them: without these, app-template writes its routes in a
# version that has no schema, and argo-cd and volsync leave out their
# ServiceMonitor.
API_VERSIONS=(
  gateway.networking.k8s.io/v1/HTTPRoute
  monitoring.coreos.com/v1
  monitoring.coreos.com/v1/ServiceMonitor
)

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
RENDER_DIR="${RENDER_DIR:-$WORKDIR/rendered}"
mkdir -p "$RENDER_DIR"

fail=0
rendered=0
skipped=0

mapfile -t APPS < <(find "$REPO_ROOT/applications" -type f -name '*.yaml' ! -name 'aoa.yaml' | sort)

expand_appset() {
  local appset="$1" outdir="$2" count i key value
  [[ "$(yq -r '.spec.generators | length' "$appset")" == 1 ]] || return 1
  count="$(yq -r '.spec.generators[0].list.elements | length' "$appset")"
  ((count > 0)) || return 1
  mkdir -p "$outdir"
  for ((i = 0; i < count; i++)); do
    yq '{"apiVersion": .apiVersion, "kind": "Application"} * .spec.template' "$appset" > "$outdir/$i.yaml"
    while IFS=$'\t' read -r key value; do
      sed -i "s|{{ *\.$key *}}|$value|g" "$outdir/$i.yaml"
    done < <(yq -r ".spec.generators[0].list.elements[$i] | to_entries | .[] | [.key, .value] | @tsv" "$appset")
    if grep -q '{{' "$outdir/$i.yaml"; then return 1; fi
  done
}

EXPANDED=()
for app in "${APPS[@]}"; do
  if [[ "$(yq -r '.kind // ""' "$app")" != "ApplicationSet" ]]; then
    EXPANDED+=("$app")
    continue
  fi
  outdir="$WORKDIR/appsets/$(basename "$app" .yaml)"
  if ! expand_appset "$app" "$outdir"; then
    echo "::error file=${app#"$REPO_ROOT"/}::cannot expand this ApplicationSet"
    fail=$((fail+1))
    continue
  fi
  EXPANDED+=("$outdir"/*.yaml)
done
APPS=("${EXPANDED[@]}")

for app in "${APPS[@]}"; do
  rel="${app#"$REPO_ROOT"/}"
  kind="$(yq -r '.kind // ""' "$app")"
  [[ "$kind" != "Application" ]] && { echo "::notice::skip non-Application $rel"; skipped=$((skipped+1)); continue; }

  # Argo CD refuses an Application whose path or value file does not exist.
  missing=0
  while IFS= read -r path; do
    [[ -z "$path" || -d "$REPO_ROOT/$path" ]] && continue
    echo "::error file=$rel::path not found: $path"
    missing=1
  done < <(yq -r '.spec.sources[] | select(.repoURL | test("/homelab-infra(\\.git)?$")) | .path // ""' "$app")

  chart_repo="$(yq -r '.spec.sources[0].repoURL // ""' "$app")"
  chart_name="$(yq -r '.spec.sources[0].chart // ""' "$app")"
  chart_ver="$(yq -r '.spec.sources[0].targetRevision // ""' "$app")"
  namespace="$(yq -r '.spec.destination.namespace // "default"' "$app")"
  name="$(yq -r '.metadata.name' "$app")"

  if [[ -z "$chart_name" ]]; then
    fail=$((fail+missing))
    echo "::notice::skip $rel (no helm chart in sources[0])"
    skipped=$((skipped+1))
    continue
  fi

  # Collect -f value files, rewriting $values/ to repo root.
  values_args=()
  while IFS= read -r vf; do
    [[ -z "$vf" ]] && continue
    path="${vf/\$values\//$REPO_ROOT/}"
    if [[ -f "$path" ]]; then
      values_args+=("-f" "$path")
    else
      echo "::error file=$rel::value file not found: $vf"
      missing=1
    fi
  done < <(yq -r '.spec.sources[0].helm.valueFiles[]? // ""' "$app")

  if ((missing)); then
    fail=$((fail+1))
    continue
  fi

  # Build chart reference. OCI registries need the oci:// prefix.
  if [[ "$chart_repo" == oci://* || "$chart_repo" == docker.io/* || "$chart_repo" == ghcr.io/* || "$chart_repo" == quay.io/* ]]; then
    chart_ref="oci://${chart_repo#oci://}/$chart_name"
    helm_args=(template "$name" "$chart_ref" --version "$chart_ver" --namespace "$namespace")
  else
    helm_args=(template "$name" "$chart_name" --repo "$chart_repo" --version "$chart_ver" --namespace "$namespace")
  fi
  helm_args+=("${values_args[@]}" "${API_VERSIONS[@]/#/--api-versions=}")

  echo "=== rendering $rel ==="
  raw="$WORKDIR/$name.raw.yaml"
  out="$RENDER_DIR/$name.yaml"
  if ! helm "${helm_args[@]}" > "$raw" 2> "$raw.err"; then
    echo "::error file=$rel::helm template failed"
    cat "$raw.err"
    fail=$((fail+1))
    continue
  fi

  # Helm 4 writes its OCI pull progress ("Pulled:" / "Digest:") to *stdout*,
  # so it lands in the manifest stream as a bogus kind-less YAML document and
  # kubeconform rejects the whole batch. Keep only real Kubernetes objects.
  # A chart may leave the namespace to Argo CD, and check-public-routes.sh needs
  # it to match a route with its policy.
  NAMESPACE="$namespace" yq 'select(.kind != null)
    | with(select(.kind == "HTTPRoute" or .kind == "SecurityPolicy"); .metadata.namespace = (.metadata.namespace // strenv(NAMESPACE)))' \
    "$raw" > "$out"
  if [[ ! -s "$out" ]]; then
    echo "::error file=$rel::helm template produced no Kubernetes objects"
    fail=$((fail+1))
    continue
  fi

  rendered=$((rendered+1))
done

kubeconform_args=(-strict -summary -skip "${KUBECONFORM_SKIP:-CustomResourceDefinition}")
for loc in "${SCHEMA_LOCATIONS[@]}"; do
  kubeconform_args+=(-schema-location "$loc")
done

# One invocation for all the charts: a missing schema is only remembered for the
# life of the process.
if ((rendered > 0)) && ! (cd "$RENDER_DIR" && kubeconform "${kubeconform_args[@]}" ./*.yaml); then
  echo "::error::kubeconform validation failed"
  fail=$((fail+1))
fi

echo "Rendered: $rendered  Skipped: $skipped  Failed: $fail"
exit "$fail"
