#!/usr/bin/env bash
set -euo pipefail

CHECK="$(dirname "${BASH_SOURCE[0]}")/build-manifests.sh"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# The failed builds do not have to wait before the next attempt.
mkdir "$WORKDIR/bin"
printf '#!/bin/sh\n' > "$WORKDIR/bin/sleep"
chmod +x "$WORKDIR/bin/sleep"
export PATH="$WORKDIR/bin:$PATH"

# manifest FILE: a ConfigMap named after the file
manifest() {
  mkdir -p "$(dirname "$1")"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\n' "$(basename "${1%.*}")" > "$1"
}

APP="$WORKDIR/app"
manifest "$APP/kustomized/listed.yaml"
manifest "$APP/kustomized/forgotten.yaml"
printf 'resources:\n  - listed.yaml\n' > "$APP/kustomized/kustomization.yaml"
manifest "$APP/plain/first.yaml"
manifest "$APP/plain/second.yml"
manifest "$APP/plain/nested/ignored.yaml"
mkdir "$APP/broken" "$APP/empty"
printf 'resources:\n  - missing.yaml\n' > "$APP/broken/kustomization.yaml"

failed=0

# expect CASE pass|MESSAGE NAMES DIR...: NAMES are those of the ConfigMaps
# written, MESSAGE is a part of the expected error.
expect() {
  local out="$WORKDIR/$1" got=pass names
  bash "$CHECK" "$out" "${@:4}" > "$out.output" 2>&1 || got=fail
  names="$(find "$out" -type f -size +0 -exec yq -N '.metadata.name' {} + | sort | xargs)"
  if [[ "$names" == "$3" ]] && { [[ "$2" == pass && "$got" == pass ]] || { [[ "$2" != pass && "$got" == fail ]] && grep -qF -- "$2" "$out.output"; }; }; then
    return
  fi
  echo "FAIL $1: expected $2 with '$3', got $got with '$names'"
  cat "$out.output"
  failed=1
}

expect forgotten-file pass listed "$APP/kustomized"
expect plain-directory pass "first second" "$APP/plain"
expect trailing-slash pass "first listed second" "$APP/kustomized/" "$APP/plain/"
expect broken-kustomization "kustomize build failed" listed "$APP/broken" "$APP/kustomized"
expect missing-directory "no directory $APP/typo" listed "$APP/typo" "$APP/kustomized"
expect empty-directory pass "" "$APP/empty"

((failed == 0)) && echo "all cases pass"
exit "$failed"
