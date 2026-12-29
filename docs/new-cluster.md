# Starting over on a new cluster

For when the cluster or Ceph is lost. The applications come back from this repository,
their secrets from [Scaleway](external-secrets.md), and their data from the
[off-site backups](restore-offsite.md), which are up to a day old.

The commands are for bash or zsh, at the root of a clone of this repository, with the
context of the new cluster selected.

## What does not come back

| Lost | What it costs |
| --- | --- |
| The Talos configuration of the nodes, unless a copy was kept elsewhere | [Write it again](#prepare-the-nodes) |
| The key of the internal CA | [Import the new CA](#bring-the-data-back) on every device |
| The disks of the virtual machines, and the machines themselves | Create them again |
| The metrics, logs and traces | Nothing brings them back |

The keys of the cluster for Scaleway are not saved either, but new ones replace them on
the way.

## Prepare the nodes

1. Install Talos, following its
   [guide for Cilium](https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium):
   without a CNI nor kube-proxy, and with KubePrism on the port that the
   [values of Cilium](../values/kube-system/cilium/base/values.yaml) give. The virtual
   machines also need the `br-int` bridge, over the `bond.int` link, which
   [Multus](../manifests/kube-system/multus-cni/daemonset.yaml) uses.
2. Keep the addresses of the nodes, as the router peers with them over BGP. Compare their
   names and their disks with
   [cluster.yaml](../manifests/rook-ceph/rook-ceph/cluster.yaml), and correct it on
   `main` if they changed.
3. Ceph only takes empty disks. **This erases what is left of the old cluster**: on each
   node, wipe the disks of that file and delete `/var/lib/rook`, as in the
   [guide of Rook](https://rook.io/docs/rook/latest-release/Getting-Started/ceph-teardown/#delete-the-data-on-hosts).

## Install Cilium and Argo CD

Argo CD installs everything else, and manages these two afterwards.

1. Install Cilium. The nodes are only `Ready` once it runs:

   ```sh
   helm install cilium cilium --repo https://helm.cilium.io/ \
     --version "$(yq '.spec.sources[0].targetRevision' applications/kube-system/cilium.yaml)" \
     --namespace kube-system \
     -f values/kube-system/cilium/base/values.yaml -f values/kube-system/cilium/homelab/values.yaml
   kubectl wait node --all --for=condition=Ready --timeout=10m
   ```

2. Install Argo CD, without its routes, whose types do not exist yet:

   ```sh
   helm install argocd argo-cd --repo https://argoproj.github.io/argo-helm \
     --version "$(yq '.spec.sources[0].targetRevision' applications/argocd/argocd.yaml)" \
     --namespace argocd --create-namespace \
     -f values/argocd/argocd/base/values.yaml -f values/argocd/argocd/homelab/values.yaml \
     --set server.httproute.enabled=false --set server.grpcroute.enabled=false --wait
   ```

3. Create the Application that creates all the others:

   ```sh
   kubectl apply --server-side -f applications/aoa.yaml
   ```

4. Open `http://localhost:8080` and log in as `admin`:

   ```sh
   kubectl port-forward -n argocd svc/argocd-server 8080:80
   ```

   In another terminal, this prints its password:

   ```sh
   kubectl get secret argocd-initial-admin-secret -n argocd -o jsonpath='{.data.password}' | base64 -d
   ```

5. Sync `aoa`.

## Sync the applications

An Application fails to sync when it uses a type or a namespace that does not exist yet,
so the first ones go in this order. Wait until each one is healthy. When a sync fails
because a webhook does not answer yet, sync again.

1. `cilium`, for the addresses of the Services.
2. `prometheus-crds`, whose types most of the others use.
3. `external-secrets`, once it has [its API key](external-secrets.md#create-the-api-key).
4. `cert-manager`, then `cert-manager-webhook-ovh`.
5. `rook-ceph`, then `ceph-csi-drivers`. Go on when both of these are `Ready`, even if
   the Application is `Degraded`:

   ```sh
   kubectl get cephcluster,cephobjectstore -n rook-ceph
   ```

6. `cloudnative-pg`, then `plugin-barman-cloud`.
7. `volsync`, which needs the snapshot types that `rook-ceph` brings.
8. `kubevirt`, then `alloy`, which reads a Secret in a namespace of KubeVirt. The
   gateways send their traces to Alloy, and are refused while its Service is missing.
9. `envoy-gateway`. It and `authentik` also write to the namespaces of other
   applications, so create them first:

   ```sh
   for ns in authentik bookjar downloads media-management wodtrack; do kubectl create namespace "$ns"; done
   ```

10. `coredns`, then `external-dns`, for the names in `newgamer.lan`.
11. `authentik`, then `argocd`, which gets its routes and its login back.
12. `pia-credentials` before the instances of Deluge, and `strimzi` before `tempo`.
13. All the others, in any order.

## Bring the data back

The applications are empty at this point.

1. [Give the cluster its keys](restore-offsite.md#give-the-cluster-its-keys). The restic
   password comes from Secret Manager.
2. [Restore each database](restore-offsite.md#restore-a-database), starting with the one
   of authentik, then [Bookjar](restore-offsite.md#restore-bookjar) and
   [the other applications](restore-offsite.md#restore-an-application), **with
   `restoreAsOf` set to a time before the loss**. VolSync makes a backup as soon as it
   has its key, so the latest one is that of the empty application.
3. Import the new CA on every device that opens `newgamer.lan`:

   ```sh
   kubectl get secret homelab-ca-tls -n cert-manager -o jsonpath='{.data.tls\.crt}' | base64 -d > homelab-ca.crt
   ```
