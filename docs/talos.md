# Managing the configuration of the nodes

The configuration of the Talos nodes is generated from [talos/](../talos/) and from the
secrets of the cluster, which are in Scaleway. How it works is in
[ARCHITECTURE.md](../ARCHITECTURE.md#configuration-of-the-nodes).

| What happened | Procedure |
| --- | --- |
| `talosctl` has no access, or its certificate expires | [Get access](#get-access) |
| A setting of the nodes changes | [Change the configuration](#change-the-configuration) |
| Talos or Kubernetes has a new version | [Upgrade](#upgrade) |
| A node, or the whole cluster, is installed again | [Install a node](#install-a-node) |

The tools come from [mise](https://mise.jdx.dev/getting-started.html): run `mise trust`,
then `mise install`. `scw` must be logged in with an account that reads the secrets of the
project.

## Get access

The certificate of the client configuration lasts a year. This writes a new one, which
gives full control over the nodes:

```sh
task talos:talosconfig -- ~/.talos/config
```

`talosctl` refuses to overwrite a file: move the old one away first.

## Change the configuration

1. Edit the patches: `common.yaml` for every node, `controlplane.yaml` for the control
   planes, or the file of one node.
2. Check them, then compare them with the nodes. The secrets are masked:

   ```sh
   task talos:validate
   task talos:diff
   ```

3. Once merged, apply to one node at a time:

   ```sh
   task talos:apply -- blade-242
   ```

   The node does not reboot. A few settings, such as those of etcd, then wait for its
   [next reboot](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/system-configuration/editing-machine-configuration#changes-which-might-need-a-reboot).
   Wait for Ceph to be healthy between two nodes:

   ```sh
   talosctl --nodes <address> reboot --drain
   ```

## Upgrade

The generated configuration holds the versions of Talos and Kubernetes. **Until they
match those of the nodes, do not apply anything**: it would bring the old ones back.

- **Kubernetes**: run `talosctl upgrade-k8s`, as in its
  [guide](https://docs.siderolabs.com/kubernetes-guides/advanced-guides/upgrading-kubernetes),
  then set `KUBERNETES_VERSION` in [cluster.env](../talos/cluster.env).
- **Talos**: set the version in [mise.toml](../mise.toml) and in the image of
  [common.yaml](../talos/patches/common.yaml), then run `talosctl upgrade` with that
  image, one node at a time, as in its
  [guide](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/lifecycle-management/upgrading-talos).
  Go through the last patch of each minor, and wait for Ceph to be healthy between two
  nodes.

Afterwards, `task talos:diff` shows what is left to apply.

## Install a node

**This erases the disk that `machine.install.diskSelector` names** in the
[patch of the node](../talos/patches/). Check that it is there, and change it if the disk
was replaced. Start the node from an image of the
[Image Factory](https://factory.talos.dev/) with the schematic of
[common.yaml](../talos/patches/common.yaml), which has the firmware of the network cards:

```sh
talosctl get disks --insecure --nodes <address>
```

Then send it its configuration:

```sh
scripts/talos.sh render <node> | talosctl apply-config --insecure --nodes <address> --file /dev/stdin
```

On a new cluster only, start etcd, once and on a single control plane, then get the
access to Kubernetes:

```sh
talosctl bootstrap --nodes 172.16.111.241
talosctl kubeconfig --nodes 172.16.111.241
```
