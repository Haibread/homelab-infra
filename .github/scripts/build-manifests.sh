#!/usr/bin/env bash
# Write what Argo CD deploys from each directory of manifests, one file per
# directory: the output of `kustomize build`, or the files themselves when there
# is no kustomization.yaml. Like Argo CD, leave the subdirectories out.
#
# Usage: build-manifests.sh OUT DIR...
set -euo pipefail

out="$1"
mkdir -p "$out"
failed=0

# build DIR FILE: remote resources make the build download, which fails at times.
build() {
  local delay
  for delay in 0 15 30; do
    sleep "$delay"
    if kustomize build "$1" > "$2"; then return; fi
  done
  return 1
}

for dir in "${@:2}"; do
  dir="${dir%/}"
  file="$out/${dir//\//_}.yaml"
  if [[ -f "$dir/kustomization.yaml" ]]; then
    echo "=== kustomize build $dir ==="
    if ! build "$dir" "$file"; then
      echo "::error file=$dir/kustomization.yaml::kustomize build failed"
      failed=1
    fi
    continue
  fi
  if [[ ! -d "$dir" ]]; then
    echo "::error::no directory $dir"
    failed=1
    continue
  fi
  mapfile -t files < <(find "$dir" -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) | sort)
  ((${#files[@]} > 0)) || continue
  yq -o yaml '.' "${files[@]}" > "$file"
done
exit "$failed"
