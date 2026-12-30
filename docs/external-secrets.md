# Managing the secrets in Scaleway

The credentials that no operator generates live in Scaleway Secret Manager, and
External Secrets Operator copies them into the cluster. How it works is in
[ARCHITECTURE.md](../ARCHITECTURE.md#secrets).

| What happened | Procedure |
| --- | --- |
| The cluster is new, or the API key is lost or leaked | [Create the API key](#create-the-api-key) |
| An application needs a new credential | [Add a secret](#add-a-secret) |
| A credential changed | [Change a value](#change-a-value) |
| An alert about External Secrets fired | [Find why a secret does not sync](#find-why-a-secret-does-not-sync) |

The commands need `scw`, logged in with an account that manages the
organization. `<project-id>` is the `projectId` of
[clustersecretstore.yaml](../manifests/external-secrets/external-secrets/clustersecretstore.yaml).

## Create the API key

1. The key belongs to an IAM application that only reads the secrets of the
   project. `scw iam application list` tells whether it exists. If not, create it,
   then give it its rights:

   ```sh
   scw iam application create name=external-secrets
   scw iam policy create name=external-secrets application-id=<application-id> rules.0.project-ids.0=<project-id> rules.0.permission-set-names.0=SecretManagerReadOnly rules.0.permission-set-names.1=SecretManagerSecretAccess
   ```

2. Create the namespace if the cluster is new:

   ```sh
   kubectl create namespace external-secrets
   ```

   To replace a key instead, delete its Secret:

   ```sh
   kubectl delete secret scaleway-credentials -n external-secrets
   ```

3. Create the key, straight into the cluster. It is kept nowhere else, since a new
   one replaces it:

   ```sh
   scw iam api-key create application-id=<application-id> description=external-secrets -o json | jq '{apiVersion: "v1", kind: "Secret", metadata: {name: "scaleway-credentials", namespace: "external-secrets"}, stringData: {"access-key": .access_key, "secret-key": .secret_key}}' | kubectl create -f -
   ```

4. Delete the key it replaces. `scw iam api-key list` gives its access key:

   ```sh
   scw iam api-key delete <access-key>
   ```

## Add a secret

1. Create it, with the namespace as its path and the name of the Kubernetes Secret
   as its name. The command prints its ID:

   ```sh
   scw secret secret create project-id=<project-id> path=/<namespace> name=<name> type=key_value
   ```

2. Give it a value, a JSON object with the keys of the Kubernetes Secret. The
   command asks for the value of `<key>`:

   ```sh
   systemd-ask-password -n '<key>:' | jq -Rs '{"<key>": .}' | scw secret version create <secret-id> data=@/dev/stdin
   ```

   If the Secret already exists in the cluster, copy it instead:

   ```sh
   kubectl get secret <name> -n <namespace> -o json | jq '.data | map_values(@base64d)' | scw secret version create <secret-id> data=@/dev/stdin
   ```

3. Add an `ExternalSecret` to the manifests of the application, such as
   [the one of Grafana](../manifests/monitoring/grafana/externalsecret-grafana-discord.yaml).
   It takes over a Secret of the same name made by hand. One whose type is not
   `Opaque` says so in `target.template.type`, like
   [the one that pulls the image of WodTrack](../manifests/wodtrack/wodtrack/externalsecret-ghcr-pull.yaml).
4. If the application only reads the Secret when it starts, put the annotation
   `reloader.stakater.com/auto: "true"` on its workload, so that Reloader restarts it
   when the value changes. This also covers its ConfigMaps;
   `secret.reloader.stakater.com/auto` leaves them out.

## Change a value

1. Create a new version as in step 2 of [Add a secret](#add-a-secret), with every
   key of the secret. `scw secret secret list project-id=<project-id>` gives its
   ID.
2. The cluster takes it within the hour. To have it at once:

   ```sh
   kubectl annotate externalsecret <name> -n <namespace> force-sync="$(date +%s)" --overwrite
   ```

   When several namespaces read the entry, such as authentik and an application that
   logs in with it, do it in each of them, one right after the other: they otherwise
   sync up to an hour apart, and hold different values until then.

3. Reloader restarts the workloads that carry its annotation. Restart by hand
   those that read the Secret as an environment variable without it:

   ```sh
   kubectl rollout restart deployment <name> -n <namespace>
   ```

4. Delete the previous version, which is billed as long as it exists:

   ```sh
   scw secret version delete <secret-id> revision=<revision>
   ```

## Find why a secret does not sync

1. Check the store. When it is not ready, no secret syncs:

   ```sh
   kubectl describe clustersecretstore scaleway
   ```

   The cause is then the API key, which [a new one](#create-the-api-key) replaces,
   Scaleway itself, or the way out to it.

2. With a ready store, read the events of the `ExternalSecret`, often a missing
   entry or key:

   ```sh
   kubectl describe externalsecret <name> -n <namespace>
   ```

3. The logs of the operator hold the answer of Scaleway:

   ```sh
   kubectl logs -n external-secrets deploy/external-secrets
   ```
