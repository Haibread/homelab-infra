#!/usr/bin/env bash
# Runs render-apps.sh on small repositories, with the real helm and kubeconform.
# Only the download of the chart is replaced, by a chart made here.
set -euo pipefail

CHECK="$(realpath "$(dirname "${BASH_SOURCE[0]}")")/render-apps.sh"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

REAL_HELM="$(command -v helm)"
export REAL_HELM CHART="$WORKDIR/chart"
mkdir -p "$WORKDIR/bin" "$CHART/templates"
cat > "$WORKDIR/bin/helm" << 'EOF'
#!/usr/bin/env bash
# helm template NAME CHART --repo URL --version VERSION OPTIONS...
exec "$REAL_HELM" template "$2" "$CHART" "${@:8}"
EOF
chmod +x "$WORKDIR/bin/helm"
export PATH="$WORKDIR/bin:$PATH"

printf 'apiVersion: v2\nname: app\nversion: 1.0.0\n' > "$CHART/Chart.yaml"
cat > "$CHART/templates/all.yaml" << 'EOF'
---
{{- if .Capabilities.APIVersions.Has "gateway.networking.k8s.io/v1/HTTPRoute" }}
apiVersion: gateway.networking.k8s.io/v1
{{- else }}
apiVersion: gateway.networking.k8s.io/v1alpha2
{{- end }}
kind: HTTPRoute
metadata:
  name: app
spec:
  {{- toYaml .Values.route | nindent 2 }}
{{- if .Capabilities.APIVersions.Has "monitoring.coreos.com/v1/ServiceMonitor" }}
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: app
spec:
  selector: {}
  endpoints:
    {{- toYaml .Values.endpoints | nindent 4 }}
{{- end }}
{{- with .Values.extra }}
---
{{ toYaml . }}
{{- end }}
EOF

# case_repo NAME: a repository where everything exists
case_repo() {
  local dir="$WORKDIR/$1"
  mkdir -p "$dir"/{applications,values,manifests/app}
  git init -q "$dir"
  cat > "$dir/values/app.yaml" << 'EOF'
route:
  hostnames:
    - app.example.com
endpoints:
  - port: http
EOF
  cat > "$dir/applications/app.yaml" << 'EOF'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: app
spec:
  destination:
    namespace: app
  sources:
    - repoURL: https://charts.example.com
      targetRevision: 1.0.0
      chart: app
      helm:
        valueFiles:
          - $values/values/app.yaml
    - repoURL: https://github.com/Haibread/homelab-infra.git
      path: manifests/app
EOF
}

# expect NAME pass|MESSAGE [FILE YQ_EXPRESSION], the expression being the change
# made to FILE. MESSAGE is a part of the expected error.
expect() {
  local dir="$WORKDIR/$1" got=pass
  case_repo "$1"
  if (($# > 2)); then
    yq -i "$4" "$dir/$3"
  fi
  (cd "$dir" && RENDER_DIR="$dir/rendered" bash "$CHECK") > "$dir/output" 2>&1 || got=fail
  if [[ "$2" == pass && "$got" == pass ]] || { [[ "$2" != pass && "$got" == fail ]] && grep -qF -- "$2" "$dir/output"; }; then
    return
  fi
  echo "FAIL $1: expected $2, got $got"
  cat "$dir/output"
  return 1
}

APP=applications/app.yaml
VALUES=values/app.yaml
pids=()
expect valid pass & pids+=($!)
expect missing-value-file "value file not found: \$values/values/typo.yaml" \
  "$APP" '.spec.sources[0].helm.valueFiles[0] |= sub("app.yaml", "typo.yaml")' & pids+=($!)
expect missing-path "path not found: manifests/typo" \
  "$APP" '.spec.sources[1].path = "manifests/typo"' & pids+=($!)
expect missing-path-without-chart "path not found: manifests/typo" \
  "$APP" 'del(.spec.sources[0]) | .spec.sources[0].path = "manifests/typo"' & pids+=($!)
expect unknown-field-in-route "HTTPRoute app is invalid" \
  "$VALUES" '.route.hostname = "app.example.com"' & pids+=($!)
expect unknown-field-in-monitor "ServiceMonitor app is invalid" \
  "$VALUES" '.endpoints[0].prot = "http"' & pids+=($!)
# Not the whole message, which differs when GitHub limits the downloads instead of
# answering that the schema does not exist.
expect kind-without-schema "Unknown app failed validation" \
  "$VALUES" '.extra = {"apiVersion": "example.com/v1", "kind": "Unknown", "metadata": {"name": "app"}}' & pids+=($!)

failed=0
for pid in "${pids[@]}"; do
  wait "$pid" || failed=1
done
((failed == 0)) && echo "all cases pass"
exit "$failed"
