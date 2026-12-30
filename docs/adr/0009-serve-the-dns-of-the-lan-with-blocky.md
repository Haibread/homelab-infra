# 0009. Serve the DNS of the LAN with Blocky

- **Status**: accepted
- **Date**: 2026-12-30

## Context

Two virtual machines of the cluster serve the DNS of the LAN: a Pi-hole, which blocks
advertising, and a second server, which does not. Neither is in git nor backed up, and
neither resolves the names of the applications, which only CoreDNS knows.

The Talos nodes use both as their first resolvers. When the whole cluster starts, the
nodes look for their images through machines that need KubeVirt and Ceph, which need
the nodes.

## Decision

Blocky serves the DNS of the LAN, in three replicas behind one address. It asks CoreDNS
for `newgamer.lan` and public resolvers for the rest.

The nodes use the router, then a public resolver, and hold the address of the
Kubernetes API themselves.

The router is the second DNS server of the LAN. It forwards `newgamer.lan` to CoreDNS
and holds the address of the Kubernetes API.

## Consequences

- Nothing that the cluster needs to start depends on a DNS server that it runs.
- The DNS of the LAN needs the network of the cluster alone, neither Ceph nor KubeVirt.
- One server gives every answer: advertising, applications and Internet.
- The configuration is in git, and the loss of a node leaves two replicas.
- No web interface: allowing a site takes a commit and a sync.
- When the whole cluster is down, the LAN keeps the Internet and the address of the
  Kubernetes API.
- Clients choose between the two servers as they like, so some advertising goes through.
- The records of the router are set by hand, outside git.
- Nothing is blocked for the pods.

## Alternatives considered

- **Pi-hole in a pod.** It has a web interface, but keeps its settings on a volume. It
  would wait for Ceph, and it has no replication of its own between two instances.
- **The blocking done by CoreDNS**, which already runs. It needs the lists as a file,
  so something else to download and refresh them, and it waits for etcd.
- **Blocky as the only server.** Everything is blocked, but the house loses its DNS with
  the cluster.
- **Keeping one virtual machine.** A system to patch, outside git, which waits for
  KubeVirt and Ceph.
