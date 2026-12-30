# homelab-infra

GitOps configuration for my homelab Kubernetes cluster. There is no
application code here — only ArgoCD `Application` manifests, Helm values and
Kustomize overlays. ArgoCD watches the `main` branch of this repository and
reconciles the cluster from it.

## Hardware

The cluster runs on four blades, two in each of two Dell PowerEdge FX2s chassis:
three are control planes, the fourth is a worker. The blades are identical, apart
from the number of SSDs given to Ceph.

|              | Per blade                                   | Cluster              |
| ------------ | ------------------------------------------- | -------------------- |
| Server       | Dell PowerEdge FC630                        | 4 blades             |
| CPU          | 2 × Intel Xeon E5-2680 v4                   | 112 cores, 224 threads |
| Memory       | 128 GB of DDR4                              | 512 GB               |
| System disk  | 480 GB SSD                                  |                      |
| Ceph disks   | 1 TB NVMe drive, and two to four 480 GB SSDs | 18 disks, 10.7 TB raw |
| Network      | 2 × 10 GbE, one active and one in reserve   |                      |

Block volumes keep three copies of their data, each on a different blade. Films,
series and other large files are on two NAS, outside the cluster, mounted over NFS.

```mermaid
flowchart TB
  internet["Internet"]
  router["UniFi Dream Machine SE<br/>router"]
  core["Cisco SX350X-24F<br/>10 GbE switch"]
  access["UniFi USW Pro 24"]
  desk["UniFi USW Lite 8 PoE"]
  wifi["2 × UniFi U6 Lite<br/>Wi-Fi"]
  nas["2 × NAS"]
  subgraph chassis["2 × Dell PowerEdge FX2s"]
    blades["4 × FC630<br/>Talos, Kubernetes, Ceph"]
  end
  bucket["Scaleway bucket"]

  internet ---|"WAN"| router
  router ---|"10 GbE"| core
  router ---|"1 GbE"| access
  router ---|"1 GbE"| wifi
  access ---|"1 GbE"| desk
  desk ---|"1 GbE"| wifi
  core ---|"10 GbE"| chassis
  core ---|"Ethernet"| nas
  blades -.->|"BGP, addresses of the Services"| router
  blades -.->|"NFS"| nas
  blades -.->|"off-site backups, every night"| bucket
```

Solid lines are cables, dotted ones are traffic.

## Layout

| Path            | Contents                                                     |
| --------------- | ------------------------------------------------------------ |
| `applications/` | ArgoCD `Application` manifests, one per app, or an `ApplicationSet` for several instances of one. `aoa.yaml` is the app-of-apps that discovers all the others. |
| `values/`       | Helm values, split into `base/` and `homelab/` per app.       |
| `manifests/`    | Kustomize overlays and raw resources applied on top of the Helm releases. |
| `talos/`        | Configuration of the Talos nodes, as patches: see [docs/talos.md](docs/talos.md). |
| `docs/`         | Rebuild and restore procedures, management of the secrets, and architecture decision records in `docs/adr/`. |
| `renovate.json` | Dependency update automation.                                 |

Adding an application is described in [CLAUDE.md](CLAUDE.md).

The reasoning behind the less obvious design choices, such as how the
PostgreSQL databases are backed up, is in [ARCHITECTURE.md](ARCHITECTURE.md).

## Validation

Nothing is deployed by CI — the `validate` workflow only checks that what is
committed would actually render and schema-validate. It runs on every push and
pull request:

| Job                        | What it checks                                                |
| -------------------------- | ------------------------------------------------------------- |
| `pre-commit`               | Formatting, YAML lint, `actionlint`, secret detection.        |
| `kubeconform (argocd applications)` | Every `applications/**` file against the real `argoproj.io` `Application` schema. |
| `kubeconform (raw manifests)`       | Every standalone file under `manifests/**`.          |
| `kustomize build + kubeconform`     | Every `kustomization.yaml` builds, and its output validates. The sections, groups and icons of the home page exist. |
| `helm template + kubeconform`       | Every `Application`, generated ones included, renders with its own value files and the API versions that charts look for in the cluster, and the output validates. Its value files and `path` directories exist. Every route of the `public` Gateway has a login, or the label `basget.io/login: none`. The blueprints of authentik only read variables its worker has, and bind every application to a group, except those open to everyone on purpose. |
| `alloy validate`                    | The deployed version of Alloy accepts its configuration. |
| `grafana alerting`                  | Grafana loads every alerting file of the ConfigMaps labelled `grafana_alert`, can run every rule, and renders the message templates. A field that it ignores is an error, and so are PromQL and LogQL that do not parse. |
| `talos validate`                    | The patches give a valid configuration for every node, and `talosctl` has the version of the nodes. |
| `renovate config validator`         | `renovate.json` is well-formed.                      |
| `gitleaks`                          | No committed secrets.                                |

All schema validation runs with `-strict`, so an unknown or misspelled field
is an error rather than a shrug. So is a kind without a schema, unless
`KUBECONFORM_SKIP` lists it in
[.github/workflows/validate.yml](.github/workflows/validate.yml).

### Running the checks locally

Install [mise](https://mise.jdx.dev/getting-started.html), then:

```bash
mise trust && mise install
mise exec -- task setup lint
```

With Docker running, `mise exec -- task grafana:validate` loads the alerting files
in a throwaway Grafana, with the versions of Grafana, Mimir and Loki that the
cluster runs.

The heavier rendering checks need `helm`, `yq`, `jq` and `kubeconform` on `PATH`
(pinned versions live in the `env:` block of
[.github/workflows/validate.yml](.github/workflows/validate.yml)):

```bash
export RENDER_DIR="$(mktemp -d)"
bash .github/scripts/render-apps.sh
bash .github/scripts/check-public-routes.sh manifests "$RENDER_DIR"
bash .github/scripts/check-home-apps.sh
bash .github/scripts/check-blueprints.sh manifests/authentik/authentik/blueprints.yaml "$RENDER_DIR/authentik.yaml"
```
