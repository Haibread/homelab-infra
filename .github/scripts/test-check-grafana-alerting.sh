#!/usr/bin/env bash
set -euo pipefail

CHECK="$(dirname "${BASH_SOURCE[0]}")/check-grafana-alerting.sh"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
failed=0

# config_map CASE NAME LABEL KEY, with the content on stdin
config_map() {
  mkdir -p "$WORKDIR/$1"
  { printf 'kind: ConfigMap\nmetadata:\n  labels:\n    %s: "true"\ndata:\n  %s: |\n' "$3" "$4"; sed 's/^/    /'; } > "$WORKDIR/$1/$2.yaml"
}

# data_sources CASE
data_sources() {
  config_map "$1" datasources grafana_datasource datasources.yaml << 'EOF'
apiVersion: 1
datasources:
  - {name: Mimir, type: prometheus, uid: mimir, url: "http://mimir.invalid", access: proxy}
  - {name: Loki, type: loki, uid: loki, url: "http://loki.invalid", access: proxy}
EOF
}

# group NAME [INTERVAL], followed by its rules
group() {
  printf 'apiVersion: 1\ngroups:\n  - orgId: 1\n    name: %s\n    folder: Tests\n    interval: %s\n    rules:\n' "$1" "${2:-1m}"
}

# rule UID [DATA_SOURCE] [EXPR] [THRESHOLD] [FIELD]
rule() {
  cat << EOF
      - uid: $1
        title: $1
        condition: threshold
        data:
          - refId: query
            relativeTimeRange: {from: 600, to: 0}
            datasourceUid: ${2:-mimir}
            model: {refId: query, instant: true, expr: '${3:-up}'}
          - refId: threshold
            datasourceUid: __expr__
            model: {refId: threshold, type: threshold, expression: query, conditions: [{evaluator: {type: ${4:-gt}, params: [0]}}]}
        for: 0s
        noDataState: NoData
        ${5:-execErrState: KeepLast}
EOF
}

# notifications TEMPLATE [PAYLOAD] [RECEIVER]
notifications() {
  cat << EOF
apiVersion: 1
templates:
  - orgId: 1
    name: test
    template: '$1'
contactPoints:
  - orgId: 1
    name: discord
    receivers:
      - uid: discord
        type: webhook
        settings:
          url: \$DISCORD_WEBHOOK_URL
          payload:
            template: '${2:-$PAYLOAD}'
policies:
  - orgId: 1
    receiver: ${3:-discord}
    routes:
      - receiver: discord
        object_matchers: [[a, "=", b]]
        group_wait: 0s
EOF
}

TEMPLATE='{{ define "payload" }}{{ coll.Dict "alerts" (len .Alerts) | data.ToJSON }}{{ end }}'

PAYLOAD='{{ template "payload" . }}'

# expect CASE pass|fail [LINE...]: the lines are the beginnings of the errors
# that the check has to print, and it may print no other.
expect() {
  local case="$1" got=pass line output
  output="$WORKDIR/$case.output"
  bash "$CHECK" "$WORKDIR/$case" > "$output" 2>&1 || got=fail
  if [[ "$got" != "$2" ]]; then
    echo "FAIL $case: expected $2, got $got"
    failed=1
  fi
  for line in "${@:3}"; do
    if ! grep -qF -- "::error file=$WORKDIR/$case/$line" "$output"; then
      echo "FAIL $case: no error starts with $line"
      failed=1
    fi
  done
  if [[ "$(grep -c '^::error' "$output")" != "$(($# - 2))" ]]; then
    echo "FAIL $case: expected $(($# - 2)) errors"
    failed=1
  fi
  if ((failed)); then cat "$output"; fi
}

data_sources valid
{
  group rules
  rule prometheus-rule
  rule loki-rule loki 'sum(count_over_time({a="b"} |= "c" [5m]))'
  # shellcheck disable=SC2016  # the `$` belong to the templates of Grafana
  rule every-field mimir up gt 'keepFiringFor: 5m
        missing_series_evals_to_resolve: 3
        isPaused: false
        labels: {a: b}
        annotations: {summary: "{{ humanizePercentage $values.query.Value }}", description: "{{ reReplaceAll `a` `b` $labels.a }}"}
        notification_settings: {receiver: discord, group_by: [alertname, grafana_folder]}'
} | config_map valid rules grafana_alert rules.yaml
notifications "$TEMPLATE" | config_map valid notifications grafana_alert notifications.yaml
expect valid pass

data_sources loaded
{
  group rules
  rule bad-threshold mimir up gtt
  rule unknown-field mimir up gt 'execErrStat: KeepLast'
  rule unknown-source mimr
  rule bad-promql mimir 'sum(up'
  rule bad-logql loki 'count_over_time({a="b"}[5m)'
  # shellcheck disable=SC2016  # same
  rule bad-summary mimir up gt 'annotations: {summary: "{{ if $labels.a }}", description: "{{ $values.query.Value }}"}'
  rule twice
} | config_map loaded rules grafana_alert rules.yaml
{ group other; rule twice; } | config_map loaded twice grafana_alert twice.yaml
{ group misspelt; rule lost; } | sed 's/^groups:/group:/' | config_map loaded misspelt grafana_alert misspelt.yaml
notifications "$TEMPLATE" '{"a": {{ len .Alerts }}' | config_map loaded notifications grafana_alert notifications.yaml
expect loaded fail \
  'rules.yaml::rule bad-threshold: ' \
  'rules.yaml::rule unknown-field: Grafana ignores the field execErrStat' \
  'rules.yaml::rule unknown-source: ' \
  'rules.yaml::rule bad-promql, query query: ' \
  'rules.yaml::rule bad-logql, query query: ' \
  'rules.yaml::rule bad-summary: failed to expand template' \
  'twice.yaml::the rule uid twice is used 2 times' \
  'misspelt.yaml::Grafana ignores the field group' \
  'notifications.yaml::payload of the receiver discord, with one firing alert: not JSON' \
  'notifications.yaml::payload of the receiver discord, with two alerts without data: not JSON' \
  'notifications.yaml::payload of the receiver discord, with one resolved alert: not JSON'

data_sources refused
{ group rules; rule bad-state mimir up gt 'execErrState: Keeplast'; } | config_map refused state grafana_alert state.yaml
{ group interval 7s; rule bad-interval; } | config_map refused interval grafana_alert interval.yaml
{ group good; rule good; } | config_map refused good grafana_alert good.yaml
notifications "${TEMPLATE% end *}" | config_map refused notifications grafana_alert notifications.yaml
notifications "$TEMPLATE" '' nobody | sed '/^templates:/,/template:/d' | config_map refused receiver grafana_alert receiver.yaml
expect refused fail \
  'state.yaml::Grafana does not start with it: ' \
  'interval.yaml::Grafana does not start with it: ' \
  'receiver.yaml::Grafana does not start with it: ' \
  'notifications.yaml::Grafana does not start with it: ' \
  'notifications.yaml::template test: '

data_sources broken
{ group rules; echo '  - name: ['; } | config_map broken rules grafana_alert rules.yaml
{ group one; rule one; } | config_map broken same-key-1 grafana_alert same.yaml
{ group two; rule two; } | config_map broken same-key-2 grafana_alert same.yaml
expect broken fail 'rules.yaml::rules.yaml: ' 'same-key-2.yaml::same.yaml is also in '

((failed == 0)) && echo "all cases pass"
exit "$failed"
