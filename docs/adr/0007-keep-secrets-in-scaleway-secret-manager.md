# 0007. Keep the secrets in Scaleway Secret Manager

- **Status**: accepted
- **Date**: 2026-12-29

## Context

The credentials that no operator generates, such as OAuth client secrets, API
tokens and webhooks, are Kubernetes Secrets created by hand. They exist in the
cluster only: no backup covers them, git does not say where they come from, and
a value that two namespaces need is copied by hand.

## Decision

These values live in Scaleway Secret Manager. External Secrets Operator reads
them with an API key that cannot write, and creates the Kubernetes Secrets from
`ExternalSecret`s kept in git.

## Consequences

- The values survive the loss of the cluster. A rebuilt cluster needs one Secret
  created by hand, the API key.
- A value is stored once, however many namespaces read it.
- The cluster depends on an external service. While it is unreachable, the
  existing Secrets stay, but none is created or updated.
- Scaleway holds the credentials, and bills each stored version.
- Whoever holds the API key reads every value.
- The Scaleway provider of the operator is in alpha: an upgrade can break it.

## Alternatives considered

- **AWS Parameter Store.** Free at this size, and its provider is stable, but it
  would make the cluster depend on AWS, which it does without.
- **OVHcloud Secret Manager.** Its documentation asks for the right to create
  secrets to use it with the operator.
- **Bitwarden Secrets Manager.** The operator reaches it through one more server
  in the cluster, which sees every value, and asks for a key that can write.
- **Vault or OpenBao in the cluster.** Their storage and backups would depend on
  the cluster they are meant to help rebuild, and someone has to unseal them.
