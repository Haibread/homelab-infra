# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This is a **GitOps homelab infrastructure** repository. There is no application code — only Kubernetes manifests, Helm values, and ArgoCD Application definitions. Deployments are driven by ArgoCD watching the `main` branch of this repo at `https://github.com/Haibread/homelab-infra.git`.

## Repository Structure

```
applications/     # ArgoCD Application manifests (one per app)
  aoa.yaml        # Root "App of Apps" — reconciles all other applications
manifests/        # Kustomize overlays, patches, and raw Kubernetes resources
  {namespace}/{app}/
values/           # Helm values files
  {namespace}/{app}/
    base/values.yaml      # Default/shared values
    homelab/values.yaml   # Environment-specific overrides
renovate.json     # Automated dependency update config
```

## Key Architectural Patterns

### Three-Source ArgoCD Pattern
Most applications use three sources:
1. **Helm chart** from a public registry (pinned version)
2. **`ref: values`** — mounts this repo so Helm can reference local value files
3. **`path: manifests/...`** — applies Kustomize overlays on top of the Helm release

```yaml
sources:
- repoURL: https://charts.example.com
  chart: chart-name
  targetRevision: "X.Y.Z"
  helm:
    valueFiles:
    - $values/values/{ns}/{app}/base/values.yaml
    - $values/values/{ns}/{app}/homelab/values.yaml
- repoURL: https://github.com/Haibread/homelab-infra.git
  targetRevision: main
  ref: values
- repoURL: https://github.com/Haibread/homelab-infra.git
  targetRevision: main
  path: manifests/{ns}/{app}/
```

### Sync Policy
All applications use server-side apply and manual sync (no auto-sync):
- `ServerSideApply=true`, `ServerSideDiff=true`
- `ApplyOutOfSyncOnly=true`, `CreateNamespace=true`
- `Validate=false` (skips kubectl schema validation)

### Networking
- **Envoy Gateway** handles all ingress via `Gateway` + `HTTPRoute` resources: the `homelab` Gateway for the LAN, the `public` one for the Internet — see `ARCHITECTURE.md`
- **Envoy AI Gateway** provides an LLM-aware gateway in front of model-serving workloads
- **Istio** is installed in `istio-system/` (service mesh — used by Knative/KServe)
- **Cilium** is the CNI with BGP Control Plane enabled
- **Multus** provides additional network interfaces for VMs
- **CoreDNS** + **external-dns** manage internal DNS records
- Domain: `newgamer.lan`

### Storage
- **Rook Ceph** for distributed storage (StorageClasses, CephBlockPools, etc.)
- **CloudNative PG** (`cnpg-system/`) operator for PostgreSQL
- **plugin-barman-cloud** (`cnpg-system/`) archives CNPG clusters' WAL and daily base backups to a per-database RGW bucket — see `ARCHITECTURE.md`

### TLS & Identity
- **cert-manager** issues certificates: `homelab-ca-issuer` for `newgamer.lan`, `letsencrypt` for `basget.io`
- **Keycloak** provides SSO / OIDC for downstream apps

### Observability Stack
Grafana, Loki (logs), Mimir (long-term metrics), Alloy (agent). Prometheus itself is not deployed as a standalone app — only `prometheus-crds` lives under `applications/monitoring/`; metric scraping is handled by Alloy shipping to Mimir.

### Autoscaling
- **KEDA** (`keda/`) serves `external.metrics.k8s.io` for `ScaledObject`s; Prometheus triggers query Mimir at `http://mimir-gateway.monitoring/prometheus` with `X-Scope-OrgID: platform-admin`

### Virtualization
- **KubeVirt** runs VMs on the cluster (Multus provides their extra NICs)

### AI / Agentic Stack (`agentic/` namespace)
- **KServe** + **Knative** (`knative-operator/`) serve ML models
- **kagent**, **ai-registry**, **overseerr-mcp** — agent runtime, model/agent registry, and an MCP server integration

### Media Stack (`media-management/` namespace)
Radarr, Sonarr, Lidarr, Bazarr, Prowlarr, Flaresolverr, Tautulli, Seerr — all using the `bjw-s/app-template` Helm chart.

## Adding a New Application

1. Create `applications/{namespace}/{app}.yaml` — ArgoCD Application manifest
2. Create `values/{namespace}/{app}/base/values.yaml` (and optionally `homelab/values.yaml`)
3. If patches/extra resources are needed, create `manifests/{namespace}/{app}/kustomization.yaml`
4. The root `aoa.yaml` auto-discovers apps in `applications/`, so no registration needed

## Dependency Updates

Renovate is configured to auto-create PRs for:
- Helm chart versions in `applications/**/*.yaml`
- Docker image tags in `values/**/*.yaml` and `manifests/**/*.yaml`
