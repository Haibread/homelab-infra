#!/usr/bin/env bash
# Fail when Grafana would refuse, ignore or fail to run a part of the alerting
# files held by the ConfigMaps labelled `grafana_alert`. The versions deployed
# in the cluster do the checks: Mimir's tool reads the PromQL, Loki's the LogQL,
# and a throwaway Grafana without network loads the files.
#
# Usage: check-grafana-alerting.sh [MANIFESTS]
#   MANIFESTS  the directory that holds the ConfigMaps (default: manifests)
set -euo pipefail
# The loops at the end of a pipe set `failed`, and a failure before them stops the script.
shopt -s lastpipe

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
manifests="${1:-manifests}"

WORKDIR="$(mktemp -d)"
container=""
cleanup() {
  [[ -z "$container" ]] || docker rm -f "$container" > /dev/null
  rm -rf "$WORKDIR"
}
trap cleanup EXIT
failed=0

# report FILE MESSAGE
report() {
  echo "::error file=$1::${2//$'\n'/ }"
  failed=1
}

# report_all, with lines of FILE<tab>MESSAGE on stdin
report_all() {
  local file message
  while IFS=$'\t' read -r file message; do
    report "$file" "$message"
  done
}

# app_version APPLICATION
app_version() {
  local app="$REPO_ROOT/applications/monitoring/$1.yaml" repo chart version
  repo="$(yq -r '.spec.sources[0].repoURL' "$app")"
  chart="$(yq -r '.spec.sources[0].chart' "$app")"
  version="$(yq -r '.spec.sources[0].targetRevision' "$app")"
  if [[ "$repo" == https://* ]]; then
    helm show chart "$chart" --repo "$repo" --version "$version"
  else
    helm show chart "oci://$repo/$chart" --version "$version"
  fi | yq -r '.appVersion'
}

# extract LABEL DIRECTORY: writes the files of the ConfigMaps to DIRECTORY, as
# the sidecar of Grafana does, and prints {file, key, content} for each.
extract() {
  local label="$1" dir="$2" file entry key content
  local -A origin=()
  mkdir "$dir"
  { grep -rl --include='*.yaml' "$label" "$manifests" || true; } | sort | while IFS= read -r file; do
    label="$label" yq -o json -I0 'select(.kind == "ConfigMap" and .metadata.labels[strenv(label)] != null) | .data' "$file" \
      | jq -c 'to_entries[]' | while IFS= read -r entry; do
      key="$(jq -r '.key' <<< "$entry")"
      if [[ -n "${origin[$key]:-}" ]]; then
        report "$file" "$key is also in ${origin[$key]}: the sidecar writes both to the same path" >&2
        continue
      fi
      origin[$key]="$file"
      jq -j '.value' <<< "$entry" > "$dir/$key"
      if ! content="$(yq -o json -I0 "$dir/$key" 2>&1)"; then
        report "$file" "$key: $content" >&2
        continue
      fi
      jq -c --arg file "$file" --arg key "$key" '{$file, $key, content: .}' <<< "$content"
    done
  done
  return "$failed"
}

extract grafana_alert "$WORKDIR/alerting" > "$WORKDIR/alerting.json"
extract grafana_datasource "$WORKDIR/datasources" > "$WORKDIR/datasources.json"

rules="$(jq -s '[.[].content.groups[]?.rules[]?] | length' "$WORKDIR/alerting.json")"
# Zero means that the manifests moved, not that everything is right.
if ((rules == 0)); then
  echo "::error::no alert rule was found in $manifests"
  exit 1
fi

jq -rs '
  [.[] | .file as $file | .content.groups[]?.rules[]? | {uid, $file}]
  | group_by(.uid)[] | select(length > 1)
  | "\(.[-1].file)\tthe rule uid \(.[0].uid) is used \(length) times, here and in \(.[0].file): Grafana only keeps one"
' "$WORKDIR/alerting.json" | report_all

grafana_image="docker.io/grafana/grafana:$(app_version grafana)"
promql_image="docker.io/grafana/mimirtool:$(app_version mimir)"
logql_image="docker.io/grafana/logcli:$(app_version loki)"
printf '%s\n' "$grafana_image" "$promql_image" "$logql_image" | xargs -P 3 -n 1 docker pull --quiet

jq -c --slurpfile datasources "$WORKDIR/datasources.json" '
  ([$datasources[].content.datasources[] | {key: .uid, value: .type}] | from_entries) as $types
  | .file as $file | .content.groups[]?.rules[]? | .uid as $uid | .data[]?
  | select(.model.expr) | {$file, $uid, refId, type: $types[.datasourceUid // ""], expr: .model.expr}
' "$WORKDIR/alerting.json" | while IFS= read -r query; do
  expr="$(jq -r '.expr' <<< "$query")"
  case "$(jq -r '.type' <<< "$query")" in
    prometheus) parse=(docker run --rm --network none "$promql_image" promql format -- "$expr") ;;
    loki) parse=(docker run --rm --network none --interactive "$logql_image" fmt) ;;
    *) continue ;;
  esac
  if ! error="$("${parse[@]}" 2>&1 > /dev/null <<< "$expr")"; then
    report "$(jq -r '.file' <<< "$query")" "$(jq -r '"rule \(.uid), query \(.refId)"' <<< "$query"): $error"
  fi
done

# The contact points take their addresses from the environment of Grafana.
mapfile -t variables < <(yq -N '.envValueFrom // {} | keys | .[]' "$REPO_ROOT"/values/monitoring/grafana/*/values.yaml | grep -v '^GF_' | sort -u)
environment=()
for variable in "${variables[@]}"; do
  environment+=(--env "$variable=http://127.0.0.1:9/$variable")
done

mkdir -p "$WORKDIR"/provisioning/{alerting,dashboards,plugins}
mv "$WORKDIR/datasources" "$WORKDIR/provisioning/datasources"
# Grafana runs as another user.
chmod -R a+rX "$WORKDIR"

password="$RANDOM$RANDOM"
container="$(docker run --detach --network none \
  --volume "$WORKDIR/provisioning:/etc/grafana/provisioning:ro" \
  --env GF_DATABASE_WAL=true \
  --env GF_LOG_CONSOLE_FORMAT=json \
  --env GF_PLUGINS_PREINSTALL_DISABLED=true \
  --env GF_SECURITY_ADMIN_PASSWORD="$password" \
  --env GF_UNIFIED_ALERTING_EXECUTE_ALERTS=false \
  "${environment[@]}" "$grafana_image")"

# api PATH [CURL OPTION...]
api() {
  docker exec --interactive "$container" curl --silent --show-error --user "admin:$password" \
    --header 'Content-Type: application/json' "${@:2}" "http://127.0.0.1:3000/api/$1"
}

# errors_since TIME [FILTER]: the errors that Grafana logged
errors_since() {
  docker logs --since "$1" "$container" 2>&1 \
    | jq -rR "fromjson? | select(.level == \"error\" and .error) | ${2:-.} | .error"
}

# wait_error TIME FILTER: the same, once there is one, as a log may come after the answer
wait_error() {
  local error=""
  for ((i = 0; i < 25; i++)); do
    error="$(errors_since "$1" "$2")"
    [[ -z "$error" ]] || break
    sleep 0.2
  done
  echo "${error:-no reason given}"
}

# It answers once the data sources are loaded, and exits when they are refused.
for ((i = 0; i < 60; i++)); do
  ! api health --fail > /dev/null 2>&1 || break
  if [[ "$(docker inspect --format '{{.State.Running}}' "$container")" != true ]]; then break; fi
  sleep 1
done
if ! api health --fail > /dev/null; then
  echo "::error::Grafana did not start: $(errors_since 0 | tail -n 1)"
  exit 1
fi

cat > "$WORKDIR/samples.json" << 'EOF'
{
  "one firing alert": [
    {"status": "firing", "labels": {"alertname": "One", "rulename": "One", "severity": "critical"},
     "annotations": {"summary": "One summary", "description": "One \"description\"", "runbook_url": "https://example.com"}}
  ],
  "two alerts without data": [
    {"status": "firing", "labels": {"alertname": "DatasourceNoData", "rulename": "One"}, "annotations": {}},
    {"status": "firing", "labels": {"alertname": "DatasourceNoData", "rulename": "Two"}, "annotations": {}}
  ],
  "one resolved alert": [
    {"status": "resolved", "labels": {"alertname": "One"}, "annotations": {"summary": "One summary"},
     "startsAt": "2020-01-01T00:00:00Z", "endsAt": "2020-01-01T01:00:00Z"}
  ]
}
EOF

# render [json], with lines of {file, what, name, template} on stdin: renders each
# one with every sample, and prints the errors for report_all. With `json`, the
# result has to be JSON.
render() {
  local request response
  jq -c --slurpfile samples "$WORKDIR/samples.json" '
    . + ($samples[0] | to_entries[] | {sample: .key, alerts: .value})
  ' | while IFS= read -r request; do
    response="$(jq -c '{name, template, alerts}' <<< "$request" \
      | api alertmanager/grafana/config/api/v1/templates/test --data @-)"
    jq -rs --argjson request "$request" --arg format "${1:-text}" '
      .[0] // {} | (if .results == null and .errors == null then {message: (.message // "no result")} else empty end),
      .errors[]?,
      (.results[]? | select($format == "json" and .name == $request.name and (try (.text | fromjson | false) catch true))
        | {message: "not JSON: \(.text)"})
      | "\($request.file)\t\($request.what)"
        + (if .kind == "invalid_template" then "" else ", with \($request.sample)" end)
        + ": \(.message | gsub("\n"; " "))"
    ' <<< "$response"
  done | sort -u
}

jq -c '.file as $file | .content.templates[]? | {$file, what: "template \(.name)", name, template}' "$WORKDIR/alerting.json" | render | report_all

# load FILE...: replaces the alerting files of Grafana, and prints why it refuses them
load() {
  local since
  rm -f "$WORKDIR"/provisioning/alerting/*
  cp "$@" "$WORKDIR/provisioning/alerting/"
  since="$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)"
  if api admin/provisioning/alerting/reload --request POST --fail < /dev/null > /dev/null 2>&1; then return; fi
  wait_error "$since" 'select(.path == "/api/admin/provisioning/alerting/reload")'
}

refusal="$(load "$WORKDIR"/alerting/*)"
if [[ -n "$refusal" ]]; then
  # Grafana stops at the first error, and does not always name the file.
  named=0
  jq -r '[.file, .key] | @tsv' "$WORKDIR/alerting.json" | while IFS=$'\t' read -r file key; do
    error="$(load "$WORKDIR/alerting/$key")"
    [[ -n "$error" ]] || continue
    report "$file" "Grafana does not start with it: $error"
    named=1
  done
  ((named)) || echo "::error::Grafana does not start with these files together: $refusal"
  exit 1
fi

# Grafana ignores a field that it does not know. Its export, which has the format
# of the files, shows what it read; it leaves out some of the fields set to zero.
{
  api 'v1/provisioning/alert-rules/export?format=json'
  api 'v1/provisioning/contact-points/export?format=json'
  api 'v1/provisioning/policies/export?format=json'
  api 'v1/provisioning/mute-timings/export?format=json'
  api v1/provisioning/templates | jq '{templates: map(. + {orgId: 1})}'
} > "$WORKDIR/loaded.json"
jq -r --slurpfile loaded "$WORKDIR/loaded.json" '
  def objects_by_name:
    (.groups[]? | {name: "group \(.folder)/\(.name)", value: del(.rules)}),
    (.groups[]?.rules[]? | {name: "rule \(.uid)", value: .}),
    (.contactPoints[]? | {name: "contact point \(.name)", value: del(.receivers)}),
    (.contactPoints[]?.receivers[]? | {name: "receiver \(.uid)", value: .}),
    (.policies[]? | {name: "notification policy", value: .}),
    (.muteTimes[]? | {name: "mute timing \(.name)", value: .}),
    (.templates[]? | {name: "template \(.name)", value: .});
  ([$loaded[] | objects_by_name] | INDEX(.name)) as $read
  | .file as $file | .content
  | (keys - ["apiVersion", "groups", "deleteRules", "contactPoints", "deleteContactPoints", "policies",
      "resetPolicies", "muteTimes", "deleteMuteTimes", "templates", "deleteTemplates"]
      | .[] | "\($file)\tGrafana ignores the field \(.)"),
    (objects_by_name | .name as $name | .value as $value
      | if $read[$name] == null then "\($file)\tGrafana does not load the \($name)"
        else $value | paths(scalars) as $path
          | select(getpath($path) | IN(null, false, 0, "", "0s") | not)
          | select($read[$name].value | try getpath($path) catch null | . == null)
          | "\($file)\t\($name): Grafana ignores the field \($path | map(tostring) | join("."))"
        end)
' "$WORKDIR/alerting.json" | report_all

# Grafana loads a rule that it cannot run. The queries themselves fail, without
# network, which is not an error of the request.
api v1/provisioning/alert-rules | jq -c --slurpfile files "$WORKDIR/alerting.json" '
  ([$files[] | .file as $file | .content.groups[]?.rules[]? | {key: .uid, value: $file}] | from_entries) as $origin
  | .[] | {file: $origin[.uid], uid, folderUID, condition: (.record.from // .condition), data, texts: ((.annotations // {}) + (.labels // {}))}
' | while IFS= read -r rule; do
  error="$(jq -c '{condition, data}' <<< "$rule" | api v1/eval --data @- | jq -rs '.[0] // {} | select(.results == null) | .message // "no result"')"
  [[ -z "$error" ]] || report "$(jq -r '.file' <<< "$rule")" "rule $(jq -r '.uid' <<< "$rule"): $error"

  # Fires the rule, with 1 as the result of every query. Grafana sends a text that
  # it cannot render as it is. That also happens to a correct one that needs a
  # label, which this result does not have, so only a syntax error counts.
  since="$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)"
  unrendered="$(jq -c '{
    folderUid: .folderUID, folderTitle: "ci",
    rule: {for: "0s", annotations: .texts, grafana_alert: {
      title: .uid, condition: "ci", no_data_state: "NoData", exec_err_state: "Error",
      data: ([.data[] | {refId, model: {refId, type: "math", expression: "1"}}]
        + [{refId: "ci", model: {refId: "ci", type: "math", expression: "1"}}]
        | map(. + {datasourceUid: "__expr__", relativeTimeRange: {from: 0, to: 0}}))}}
  }' <<< "$rule" | api v1/rule/test/grafana --data @- | jq -rs --argjson rule "$rule" '
    (.[0] | if type == "array" and length == 1 then .[0].annotations else {} end) as $rendered
    | $rule.texts | to_entries[] | select(.value | contains("{{"))
    | select($rendered[.key] == null or $rendered[.key] == .value) | .key')"
  if [[ -n "$unrendered" ]]; then
    wait_error "$since" 'select(.msg == "Error in expanding template")' \
      | { grep -E '^no reason given$|error parsing template' || true; } \
      | while IFS= read -r error; do
      report "$(jq -r '.file' <<< "$rule")" "rule $(jq -r '.uid' <<< "$rule"): $error"
    done
  fi
done

# A template of a contact point can call those of every file.
jq -cs '
  ([.[].content.templates[]?.template] | join("\n")) as $templates
  | .[] | .file as $file | .content.contactPoints[]?.receivers[]? | select(.settings.payload.template)
  | {$file, what: "payload of the receiver \(.uid)", name: "ci.payload",
     template: "\($templates)\n{{ define \"ci.payload\" }}\(.settings.payload.template){{ end }}"}
' "$WORKDIR/alerting.json" | render json | report_all

echo "Files: $(wc -l < "$WORKDIR/alerting.json")  Rules: $rules"
exit "$failed"
