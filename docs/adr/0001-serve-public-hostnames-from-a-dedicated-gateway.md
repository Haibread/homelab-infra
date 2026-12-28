# 0001. Serve public hostnames from a dedicated gateway

- **Status**: accepted
- **Date**: 2026-12-28

## Context

The public `basget.io` hostnames are served by an Nginx Proxy Manager VM, the
only entry point from the Internet. It terminates TLS and proxies to the
`homelab` Gateway or to hosts outside the cluster. Its configuration lives in
its own database, outside git, and the VM is to be retired.

The `homelab` Gateway accepts routes from every namespace, on HTTP as well as
HTTPS, and serves internal applications such as Argo CD. Envoy picks the route
from the `Host` header, which the client controls.

## Decision

A second Gateway, `public`, serves `*.basget.io` with its own Envoy Deployment
and its own address. Only listed namespaces may attach routes to it, and plain
HTTP is redirected.

Its certificate is a Let's Encrypt wildcard, obtained by cert-manager over
DNS-01 through `cert-manager-webhook-ovh`.

## Consequences

- An internal application cannot be reached from the Internet by mistake: it
  takes a route that names the `public` Gateway.
- Filtering, authentication and rate limiting can apply to public traffic
  without touching the LAN.
- The public configuration is reviewed in git like the rest of the cluster.
- The cluster becomes a single point of failure for hosts outside it that are
  published through the gateway.
- Two more Envoy pods run permanently.
- An application served under both domains names both Gateways in its routes.
- Certificates depend on the OVH API and on a community webhook. A credential
  able to edit the `basget.io` zone is stored in the cluster.

## Alternatives considered

- **Forward the public ports to the `homelab` Gateway.** Every internal
  application would be one forged `Host` header away from the Internet.
- **Keep Nginx Proxy Manager in front.** A VM to patch and a configuration that
  cannot be reviewed or rebuilt from git.
- **HTTP-01 certificates.** No DNS credential in the cluster, but no wildcard,
  and issuance needs port 80 to reach the gateway, so no certificate could be
  obtained before traffic is switched to it.
