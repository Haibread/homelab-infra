# homelab-infra

[![validate](https://github.com/Haibread/homelab-infra/actions/workflows/validate.yml/badge.svg?branch=main)](https://github.com/Haibread/homelab-infra/actions/workflows/validate.yml)

My homelab, described in git: a Kubernetes cluster on four blade servers, two NAS and
the network between them. ArgoCD watches the `main` branch of this repository, and
applies a change when it is asked to sync.

There is no application code here, only ArgoCD `Application` manifests, Helm values
and Kustomize overlays.

## What runs on it

| For                    | With                                                              |
| ---------------------- | ----------------------------------------------------------------- |
| **Media**              | Jellyfin, Plex, Radarr, Sonarr, Lidarr, Seerr, SFTPGo             |
| **Games**              | Palworld, Minecraft with Cobblemon                                |
| **Home-made**          | Bookjar, WodTrack, [godisco](https://github.com/Haibread/godisco) |
| **Nodes and delivery** | Talos Linux, ArgoCD, Renovate                                     |
| **Network**            | Cilium with BGP, Envoy Gateway, cert-manager, Blocky, CoreDNS     |
| **Storage**            | Rook Ceph, CloudNativePG                                          |
| **Backups**            | VolSync with restic, Barman Cloud, Litestream                     |
| **Login and security** | authentik, External Secrets, CrowdSec                             |
| **Observability**      | Grafana, Mimir, Loki, Tempo, Alloy                                |

The full list is the content of [applications/](applications/). How the parts fit
together, and why, is in [ARCHITECTURE.md](ARCHITECTURE.md).

## Hardware

**112 cores, 512 GB of memory and 10.7 TB of flash for the cluster, 280 TB of raw disks
on the NAS.**

<p align="center">
  <img src="docs/images/hardware.svg" width="820" alt="Overview of the homelab: the Internet reaches a UniFi Dream Machine SE, then a Cisco 10 GbE switch, which connects the Kubernetes cluster, two NAS and a second server. The cluster has four blades of 28 cores and 128 GB of memory, in two Dell PowerEdge FX2s chassis.">
</p>

Three blades are control-plane nodes, the fourth is a worker, and all of them run
applications and Ceph. Block volumes keep three copies of their data, each on a
different blade. Films, series and other large files stay on the NAS, mounted over NFS.
[A copy of the databases and volumes](ARCHITECTURE.md#off-site-backups) leaves the house
every night.

<details>
<summary><b>Every disk, every cable</b></summary>

<p align="center">
  <img src="docs/images/hardware-detail.svg" width="900" alt="Wiring of the homelab: a UniFi Dream Machine SE leads to a Cisco 10 GbE switch, which connects two NAS, a second server and two Dell PowerEdge FX2s chassis. Each chassis holds two blades, with their disks, and two I/O modules, one for the active links and one for the standby ones. The disks of the blades and of the NAS are drawn one by one.">
</p>

| Each blade  | Dell PowerEdge FC630                                                |
| ----------- | ------------------------------------------------------------------- |
| CPU         | 2 × Intel Xeon E5-2680 v4, 28 cores and 56 threads                  |
| Memory      | 4 × 32 GB of DDR4, 20 slots free                                    |
| System disk | 480 GB SATA SSD (SAS in `blade-243`)                                |
| Ceph, NVMe  | Corsair Force MP600, 1 TB                                           |
| Ceph, SSD   | 4 × SanDisk 480 GB in a PowerEdge FD332 sled (2 in `blade-243`)     |
| Network     | 2 × 10 GbE, one active, one standby, each on its own FN 410S module |

| NAS    | Dell PowerEdge R630                 | HP ProLiant DL380e Gen8         |
| ------ | ----------------------------------- | ------------------------------- |
| System | TrueNAS SCALE                       | TrueNAS CORE                    |
| CPU    | 2 × Intel Xeon E5-2673 v3, 24 cores | Intel Xeon E5-2430L v2, 6 cores |
| Memory | 256 GB of DDR4                      | 96 GB of DDR3                   |

</details>

## Layout

| Path            | Contents                                                     |
| --------------- | ------------------------------------------------------------ |
| `applications/` | ArgoCD `Application` manifests, one per app, or an `ApplicationSet` for several instances of one. `aoa.yaml` is the app-of-apps that discovers all the others. |
| `values/`       | Helm values per app: `base/`, and `homelab/` for overrides.   |
| `manifests/`    | Kustomize overlays and raw resources applied on top of the Helm releases. |
| `talos/`        | Configuration of the Talos nodes, as patches: see [docs/talos.md](docs/talos.md). |
| `docs/`         | Rebuild and restore procedures, management of the access and of the secrets, and architecture decision records in `docs/adr/`. |
| `renovate.json` | Dependency update automation.                                 |

Adding an application is described in [CLAUDE.md](CLAUDE.md).

## Validation

Nothing is deployed by CI — the `validate` workflow only checks that what is
committed would actually render and schema-validate. It runs on every push and
pull request.

<details>
<summary><b>What each job checks</b></summary>

| Job                        | What it checks                                                |
| -------------------------- | ------------------------------------------------------------- |
| `pre-commit`               | Formatting, YAML lint, `actionlint`, `shellcheck`, `renovate.json`, secret detection. |
| `kubeconform (argocd applications)` | Every `applications/**` file against the real `argoproj.io` `Application` schema. |
| `kubeconform (raw manifests)`       | Every standalone file under `manifests/**`.          |
| `kustomize build + kubeconform`     | Every `kustomization.yaml` builds, and its output validates. The sections, groups and icons of the home page exist. |
| `helm template + kubeconform`       | Every `Application`, generated ones included, renders with its own value files and the API versions that charts look for in the cluster, and the output validates. Its value files and `path` directories exist. Every route of the `public` Gateway, as Argo CD would deploy it, has a login, or the label `basget.io/login: none`. The blueprints of authentik only read variables its worker has, and bind every application to a group, except those open to everyone on purpose. |
| `alloy validate`                    | The deployed version of Alloy accepts its configuration. |
| `grafana alerting`                  | Grafana loads every alerting file of the ConfigMaps labelled `grafana_alert`, can run every rule, and renders the message templates. A field that it ignores is an error, and so are PromQL and LogQL that do not parse. |
| `talos validate`                    | The patches give a valid configuration for every node, and `talosctl` has the version of the nodes. |
| `gitleaks`                          | No committed secrets.                                |

</details>

All schema validation runs with `-strict`, so an unknown or misspelled field
is an error rather than a shrug. So is a kind without a schema, unless
`KUBECONFORM_SKIP` lists it in
[.github/workflows/validate.yml](.github/workflows/validate.yml).

<details>
<summary><b>Running the checks locally</b></summary>

Install [mise](https://mise.jdx.dev/getting-started.html), then:

```bash
mise trust && mise install
mise exec -- task setup lint
```

With Docker running, `mise exec -- task grafana:validate` loads the alerting files
in a throwaway Grafana, with the versions of Grafana, Mimir and Loki that the
cluster runs.

The heavier rendering checks, in a shell where
[mise is activated](https://mise.jdx.dev/getting-started.html#activate-mise):

```bash
export RENDER_DIR="$(mktemp -d)" BUILD_DIR="$(mktemp -d)"
bash .github/scripts/render-apps.sh
yq -r '(.spec.template.spec // .spec).sources[].path // ""' applications/*/*.yaml \
  | grep '^manifests/' | sort -u | xargs bash .github/scripts/build-manifests.sh "$BUILD_DIR"
bash .github/scripts/check-public-routes.sh "$BUILD_DIR" "$RENDER_DIR"
bash .github/scripts/check-home-apps.sh
bash .github/scripts/check-blueprints.sh manifests/authentik/authentik/blueprints.yaml "$RENDER_DIR/authentik.yaml"
```

</details>
