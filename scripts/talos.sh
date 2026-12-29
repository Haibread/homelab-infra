#!/usr/bin/env bash
# Builds the machine configuration of the Talos nodes from talos/ and the secrets of
# the cluster, neither of which holds the other.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=talos/cluster.env
source talos/cluster.env

usage() {
  cat >&2 <<'EOF'
usage: talos.sh validate             check the patches, without the secrets nor the nodes
       talos.sh diff [node...]       show what applying would change, on every node by default
       talos.sh apply <node>         apply the configuration, after a confirmation
       talos.sh render <node>        print the configuration, secrets included
       talos.sh talosconfig <file>   write a new client configuration
EOF
  exit 2
}

die() {
  echo "error: $*" >&2
  exit 1
}

role_of() {
  case " $CONTROL_PLANES | $WORKERS " in
    *" $1 "*"|"*) echo controlplane ;;
    *"|"*" $1 "*) echo worker ;;
    *) die "unknown node: $1" ;;
  esac
}

address_of() {
  yq -e 'select(.kind == "VLANConfig") | .addresses[0].address | sub("/.*", "")' "talos/patches/$1.yaml"
}

read_secrets() {
  local project_id
  project_id="$(yq -e .spec.provider.scaleway.projectId \
    manifests/external-secrets/external-secrets/clustersecretstore.yaml)"
  scw secret version access-by-path project-id="$project_id" \
    secret-path="$SECRETS_PATH" secret-name="$SECRETS_NAME" revision=latest -o json |
    jq -er .data | base64 -d
}

# The disk is emptied because it defaults to /dev/sda, which belongs to Ceph on some nodes.
generate() {
  talosctl gen config "$CLUSTER_NAME" "$CLUSTER_ENDPOINT" \
    --with-secrets <(printf '%s\n' "$secrets") \
    --kubernetes-version "$KUBERNETES_VERSION" \
    --talos-version "$TALOS_VERSION_CONTRACT" --install-disk "" "$@"
}

render() {
  local node="$1" role
  role="$(role_of "$node")"
  local patches=(--config-patch @talos/patches/common.yaml)
  if [[ "$role" == controlplane ]]; then
    patches+=(--config-patch @talos/patches/controlplane.yaml)
  fi
  generate "${patches[@]}" --config-patch "@talos/patches/$node.yaml" \
    --output-types "$role" --output -
}

# The diff of a node quotes the lines around a change, which can be secrets. The names of
# the fields catch those of a node that does not have the ones of the bundle.
mask() {
  local text value
  text="$(cat)"
  while IFS= read -r value; do
    text="${text//"$value"/<secret>}"
  done < <(yq '.. | select(tag == "!!str")' <<<"$secrets")
  if grep -qE 'PRIVATE KEY|LS0tLS1' <<<"$text"; then
    die "a secret is left in the output, which is not shown"
  fi
  sed -E 's/^([-+ ][- ]*(id|[[:alnum:]]*(token|secret|key|password|auth)):).*/\1 <secret>/I' <<<"$text"
}

apply_config() {
  local node="$1" address
  shift
  address="$(address_of "$node")"
  render "$node" | talosctl --endpoints "$address" --nodes "$address" \
    apply-config --file /dev/stdin --mode no-reboot "$@" 2>&1 | mask
}

validate() {
  local node image_version client_version
  secrets="$(talosctl gen secrets --talos-version "$TALOS_VERSION_CONTRACT" --output-file /dev/stdout --force)"
  for node in $CONTROL_PLANES $WORKERS; do
    render "$node" | talosctl validate --mode metal --strict --config /dev/stdin
  done
  image_version="$(yq -e 'select(.machine) | .machine.install.image | sub(".*:", "")' talos/patches/common.yaml)"
  client_version="$(talosctl version --client --short | awk '/Talos/ { print $2 }')"
  [[ "$image_version" == "$client_version" ]] ||
    die "talosctl is $client_version in mise.toml, the image is $image_version in talos/patches/common.yaml"
}

[[ $# -ge 1 ]] || usage
command="$1"
shift

case "$command" in
  validate)
    validate
    ;;
  diff)
    [[ $# -ge 1 ]] || read -ra nodes <<<"$CONTROL_PLANES $WORKERS"
    [[ $# -eq 0 ]] || nodes=("$@")
    secrets="$(read_secrets)"
    for node in "${nodes[@]}"; do
      echo "=== $node"
      apply_config "$node" --dry-run
    done
    ;;
  apply)
    [[ $# -eq 1 ]] || usage
    secrets="$(read_secrets)"
    apply_config "$1" --dry-run
    read -rp "Type $1 to apply this: " answer
    [[ "$answer" == "$1" ]] || die "nothing was applied"
    apply_config "$1"
    ;;
  render)
    [[ $# -eq 1 ]] || usage
    [[ ! -t 1 ]] || die "the output holds secrets: pipe it into talosctl"
    secrets="$(read_secrets)"
    render "$1"
    ;;
  talosconfig)
    [[ $# -eq 1 ]] || usage
    secrets="$(read_secrets)"
    (umask 077 && generate --output-types talosconfig --output "$1")
    endpoints=()
    for node in $CONTROL_PLANES; do endpoints+=("$(address_of "$node")"); done
    talosctl --talosconfig "$1" config endpoint "${endpoints[@]}"
    ;;
  *)
    usage
    ;;
esac
