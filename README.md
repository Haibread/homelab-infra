# homelab-infra

[![validate](https://github.com/Haibread/homelab-infra/actions/workflows/validate.yml/badge.svg?branch=main)](https://github.com/Haibread/homelab-infra/actions/workflows/validate.yml)

GitOps configuration for my homelab Kubernetes cluster: Talos Linux, Cilium, Rook
Ceph and ArgoCD, on four blade servers. There is no application code here — only
ArgoCD `Application` manifests, Helm values and Kustomize overlays. ArgoCD watches
the `main` branch of this repository and reconciles the cluster from it.

## Hardware

**Four blades, 112 cores, 512 GB of memory, 10.7 TB of flash in Ceph, and 280 TB of
raw disks on two NAS.**

<p align="center">
  <img src="docs/images/hardware.svg" width="900" alt="Wiring of the homelab: a UniFi Dream Machine SE leads to a Cisco 10 GbE switch, which connects two NAS, a server for Plex and two Dell PowerEdge FX2s chassis. Each chassis holds two blades, with their disks, and two I/O modules, one for the active links and one for the standby ones. The disks of the blades and of the NAS are drawn one by one.">
</p>

Three blades are control-plane nodes, the fourth is a worker, and all of them run
applications and Ceph.

| In each blade | Dell PowerEdge FC630                                               |
| ------------- | ------------------------------------------------------------------ |
| CPU           | 2 × Intel Xeon E5-2680 v4, 28 cores and 56 threads                 |
| Memory        | 4 × 32 GB of DDR4, 20 slots free                                   |
| System disk   | 480 GB SATA SSD                                                    |
| Ceph, NVMe    | Corsair Force MP600, 1 TB                                          |
| Ceph, SSD     | 4 × SanDisk 480 GB in a PowerEdge FD332 sled (2 in `blade-243`)    |
| Network       | 2 × 10 GbE, one active, one standby, each on its own I/O module    |

| NAS     | Dell PowerEdge R630                   | HP ProLiant DL380e Gen8         |
| ------- | ------------------------------------- | ------------------------------- |
| System  | TrueNAS SCALE                         | TrueNAS CORE                    |
| CPU     | 2 × Intel Xeon E5-2673 v3, 24 cores   | Intel Xeon E5-2430L v2, 6 cores |
| Memory  | 256 GB of DDR4                        | 96 GB of DDR3                   |
| Disks   | 12 × 14 TB in a SAS shelf, 8 × 900 GB | 4 × 14 TB, 4 × 10 TB, 4 × 2 TB  |
| Network | 10 GbE                                | 10 GbE                          |

| Around them    | Model                                                                              |
| -------------- | ---------------------------------------------------------------------------------- |
| Chassis        | 2 × Dell PowerEdge FX2s, each with two FN 410S modules and two FD332 storage sleds |
| Plex server    | HPE ProLiant, VMware ESXi                                                          |
| Router         | UniFi Dream Machine SE                                                             |
| 10 GbE switch  | Cisco SX350X-24F                                                                   |
| Other switches | UniFi USW Pro 24, USW Lite 8 PoE                                                   |
| Wi-Fi          | 2 × UniFi U6 Lite                                                                  |

Block volumes keep three copies of their data, each on a different blade. Films,
series and other large files stay on the two NAS, mounted over NFS, and
[a copy of the databases and volumes](ARCHITECTURE.md#off-site-backups) leaves the
house every night.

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
