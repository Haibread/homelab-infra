# 0002. Authenticate users with authentik

- **Status**: accepted
- **Date**: 2026-12-28

## Context

Every application exposed by the cluster needs single sign-on, and some of them
are reachable from the Internet. Several, such as Tautulli or the `*arr`
applications, do not speak OIDC.

Keycloak runs in the cluster as a trial. Its only declared client,
`ai-registry`, is not connected to it, and its realms are not described in this
repository. An authentik instance also exists outside the cluster, unused and
several major versions behind.

## Decision

authentik is the identity provider of the cluster, deployed from its Helm chart
on a CloudNativePG database. It starts empty: nothing is imported from the
Keycloak trial nor from the older authentik instance.

Applications that speak OIDC are clients of authentik. For the others, Envoy
Gateway is the OIDC client, through a `SecurityPolicy` on their route.

Users log in on `auth.basget.io`, from the Internet as well as from the LAN.
Administration is only possible from the LAN.

## Consequences

- Login rules are blueprints, reviewed in git like the rest of the cluster.
- An application gets a login without any support for one.
- The external authorization slot of a `SecurityPolicy`, of which there is only
  one, stays free for another filter.
- authentik is a single point of failure: when it is down, nobody can start a
  session on any application behind it.
- The login page is exposed to the Internet, which makes authentik's security
  releases urgent.
- An application authenticated by the gateway is protected on that route only:
  whoever reaches its Service by another path gets no login.
- Two Secrets, the signing key and the first admin password, are created by
  hand.

## Alternatives considered

- **Keep Keycloak.** Its realms are configured in its interface or by an extra
  tool, where authentik reads blueprints natively.
- **The authentik proxy, as an external authorization service.** It would take
  the only such slot of the `SecurityPolicy`, and needs an outpost to run.
- **Upgrade the older authentik instance.** Each major version has to be
  crossed in turn, to recover data nobody uses.
