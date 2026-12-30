# Restoring authentik

authentik logs users in to every application. Its state is one PostgreSQL
database, `authentik-pg`, whose changes reach the `authentik-pg-backups` bucket
within five minutes and stay recoverable for 30 days. How it works is in
[ARCHITECTURE.md](../ARCHITECTURE.md#single-sign-on).

| What happened | Procedure |
| --- | --- |
| Nobody can log in | [Find what is down](#find-what-is-down) |
| An application is needed while the login is down | [Get in without authentik](#get-in-without-authentik) |
| The administrator lost their password or second factor | [Get back into the admin account](#get-back-into-the-admin-account) |
| The database is lost or corrupt | [Restore the database](#restore-the-database) |
| Something was deleted by mistake | [Restore the database](#restore-the-database), at a point in time |
| A new version of authentik was deployed | [Check an upgrade](#check-an-upgrade) |
| A new version broke authentik | [Undo an upgrade](#undo-an-upgrade) |
| The namespace, the bucket or Ceph is lost | [Start over on an empty database](#start-over-on-an-empty-database), then restore the [off-site backup](restore-offsite.md#restore-a-database) |
| A Secret has to change | [Secrets](#secrets) |

## Find what is down

Ask authentik the same question through its two names, from the LAN:

```sh
curl -sS -o /dev/null -w '%{http_code}\n' https://auth.basget.io/application/o/argocd/.well-known/openid-configuration
```

```sh
curl -sSk -o /dev/null -w '%{http_code}\n' https://auth.newgamer.lan/application/o/argocd/.well-known/openid-configuration
```

| `auth.basget.io` | `auth.newgamer.lan` | Where to look |
| --- | --- | --- |
| `200` | `200` | The path from the cluster to its own public address, which the alert uses: DNS, then the router |
| fails | `200` | DNS, the router, the certificate, or the `public` Gateway |
| fails | fails | authentik or its database |

For the public side:

```sh
kubectl get gateway,certificate,pods -n envoy-gateway
```

For authentik and its database:

```sh
kubectl get cluster,pods -n authentik
```

A pod in `CreateContainerConfigError` misses one of the
[Secrets](#secrets), which `kubectl describe` names.

## Get in without authentik

- **Argo CD** keeps its local `admin` account, on
  `https://argocd.newgamer.lan`.
- **Grafana** keeps its own too. Forward its port, then open
  `http://localhost:3000/login`:

  ```sh
  kubectl port-forward -n monitoring svc/grafana 3000:80
  ```

  This prints the password of `admin`:

  ```sh
  kubectl get secret grafana-admin -n monitoring -o jsonpath='{.data.admin-password}' | base64 -d
  ```

- **The applications behind the gateway's login** open the same way, with the
  Service and the port that `kubectl get svc -n media-management` and
  `kubectl get svc -n downloads` give. For example, for Radarr on
  `http://localhost:7878`:

  ```sh
  kubectl port-forward -n media-management svc/radarr 7878
  ```

- **Bookjar** can [go back to a password](restore-bookjar.md#go-back-to-the-password).
- **SFTPGo** still takes SFTP connections, unless it restarted during the outage.

## Get back into the admin account

This prints the path of a link that logs `akadmin` in once, with neither password
nor second factor, during the next 10 minutes:

```sh
kubectl exec -n authentik deploy/authentik-worker -- ak create_recovery_key 10 akadmin
```

Open it on the LAN name: `https://auth.newgamer.lan/recovery/use-token/…/`. Then, in
the settings of the account, under **Credentials**, remove the lost device and
enrol another one.

### Recovery codes

They replace the second factor when the phone is lost, without access to the
cluster. On `https://auth.newgamer.lan/if/user/`, in the settings, under
**Credentials**, enrol **Static tokens**. authentik shows six codes, each of which
works once. Keep them outside the cluster.

## Check the backup

Do this before any procedure that deletes the database. It rebuilds the database
from the bucket alone, next to the real one, and touches neither.

1. Create a second cluster. `imageName` has to be the one of
   [database.yaml](../manifests/authentik/authentik/database.yaml), and
   `serverName` the one its `plugins` entry gives, or `authentik-pg` when it gives
   none:

   ```sh
   kubectl create -f - <<'EOF'
   apiVersion: postgresql.cnpg.io/v1
   kind: Cluster
   metadata:
     name: authentik-pg-check
     namespace: authentik
   spec:
     instances: 1
     imageName: ghcr.io/cloudnative-pg/postgresql:19.0-system-trixie
     bootstrap:
       recovery:
         source: backup
     externalClusters:
       - name: backup
         plugin:
           name: barman-cloud.cloudnative-pg.io
           parameters:
             barmanObjectName: authentik-pg-backups
             serverName: authentik-pg
     storage:
       size: 10Gi
   EOF
   ```

2. Wait until it is healthy:

   ```sh
   kubectl get cluster authentik-pg-check -n authentik --watch
   ```

3. Count the users, and read the time of the last event:

   ```sh
   kubectl exec -n authentik authentik-pg-check-1 -c postgres -- psql app -c 'select (select count(*) from authentik_core_user) as users, (select max(created) from authentik_events_event) as last_event'
   ```

4. Remove it:

   ```sh
   kubectl delete cluster authentik-pg-check -n authentik
   ```

If it gives an error or the wrong users, stop there: the database in place may be
the only good copy.

## Restore the database

This deletes the database, and rebuilds it from the bucket. Nobody can log in
meanwhile.

1. [Check the backup](#check-the-backup).
2. In [database.yaml](../manifests/authentik/authentik/database.yaml), tell the
   cluster to start from the backup, and to write its own backups under a new
   name. It refuses to start on a name that already holds some. On `main`:

   ```yaml
   spec:
     bootstrap:
       recovery:
         source: backup
         database: app
         owner: app
     externalClusters:
       - name: backup
         plugin:
           name: barman-cloud.cloudnative-pg.io
           parameters:
             barmanObjectName: authentik-pg-backups
             serverName: authentik-pg
     plugins:
       - name: barman-cloud.cloudnative-pg.io
         isWALArchiver: true
         parameters:
           barmanObjectName: authentik-pg-backups
           serverName: authentik-pg-2
   ```

   After an earlier restore, `externalClusters` takes the name that `plugins`
   had, and `plugins` the next one.

   To go back to a point in time, in UTC, add under `recovery`:

   ```yaml
         recoveryTarget:
           targetTime: "2030-01-31 18:00:00+00"
   ```

3. Stop authentik and delete the database:

   ```sh
   kubectl scale deployment authentik-server authentik-worker -n authentik --replicas 0
   ```

   ```sh
   kubectl delete cluster authentik-pg -n authentik
   ```

   Wait until this one returns. A new cluster that finds a volume of the old one
   still being deleted stays `unrecoverable`, and this step has to be done again:

   ```sh
   kubectl wait pod,pvc -n authentik -l cnpg.io/cluster=authentik-pg --for=delete --timeout=5m
   ```

4. Sync the `authentik` Application. The pods of authentik wait for the database,
   then start.
5. Take a backup right away, since the new name holds none:

   ```sh
   kubectl create -f - <<'EOF'
   apiVersion: postgresql.cnpg.io/v1
   kind: Backup
   metadata:
     generateName: authentik-pg-restored-
     namespace: authentik
   spec:
     cluster:
       name: authentik-pg
     method: plugin
     pluginConfiguration:
       name: barman-cloud.cloudnative-pg.io
   EOF
   ```

6. Review the users and the members of each group in the admin interface. What was
   removed after the chosen time is back.

Leave `bootstrap` and `externalClusters` in the file: they are only read when the
cluster is created. The backups under the old name are no longer cleaned up, and
can be deleted from the bucket 30 days later.

## Check an upgrade

A blueprint that the new version refuses raises no alert, and Argo CD stays healthy.
What it set before stays in place, but its later changes no longer apply. In the
admin interface, under **Customization** > **Blueprints**:

1. Wait until each blueprint is successful. authentik applies those that come with
   the new version when the worker starts.
2. Click **Apply** on each one whose path starts with `mounted/`, then check that it
   is still successful. They come from this repository, and authentik does not try
   them again by itself: it only applies a file that changed.

The row of a failed one opens on its tasks, whose logs name the refused entry. Fix it
in [blueprints.yaml](../manifests/authentik/authentik/blueprints.yaml), or
[undo the upgrade](#undo-an-upgrade).

## Undo an upgrade

authentik migrates its database when it starts, and an older version does not run
on a newer database. Put the previous `targetRevision` back in
[authentik.yaml](../applications/authentik/authentik.yaml), in the same commit as
the [restore](#restore-the-database) to a time before the upgrade.

## Start over on an empty database

The bucket is in the same Ceph cluster as the database. When both are lost, or
when the namespace was deleted, it cannot be used any more: Rook refuses to give
the old bucket to a new claim. The configuration comes back from this repository.
The users, their groups and their second factors come back from the
[off-site backup](restore-offsite.md#restore-a-database), after step 2. Without it, the
next steps enter them again.

1. If the old bucket still exists, give the new one another name, the same in both
   files: `bucketName` in
   [bucket-authentik-pg-backups.yaml](../manifests/authentik/authentik/bucket-authentik-pg-backups.yaml)
   and `destinationPath` in
   [objectstore-authentik-pg.yaml](../manifests/authentik/authentik/objectstore-authentik-pg.yaml).
2. Sync the `authentik` Application.
3. Log in as `akadmin` on `https://auth.newgamer.lan`, with the password that
   `bootstrap-password-hash` comes from.
4. In the admin interface, open the list of blueprints and wait until each one is
   successful. A failed one is tried again within the hour, and the login is not
   hardened until then.
5. Create the users again, with the same usernames: Grafana and SFTPGo recognise
   them by it. Their email address is what links their Google or GitHub account.
   Then add them to their groups.

## Secrets

They come from [Scaleway](external-secrets.md), and come back by themselves in a new
cluster. The worker does not start while one of them is missing, and nothing of
authentik does without `authentik-secrets`.

| Secret, in `authentik` | Keys | What a new value costs |
| --- | --- | --- |
| `authentik-secrets` | `secret-key`, `bootstrap-password-hash` | Everyone logs in again. The hash is only read on an empty database |
| `google-login`, `github-login` | `client-id`, `client-secret` | A new client secret to create at that provider |
| `oidc-<application>`, such as `oidc-home`: all those that [values.yaml](../values/authentik/authentik/base/values.yaml) names | `client-secret` | The application has to read it too |
| `authentik-discord` | `webhook-url` | Grafana reads the same entry, `/monitoring/grafana-discord` |

The certificate of the login also depends on `ovh-credentials`, in `cert-manager`:
without it, the certificate is not renewed. A new value takes a new token for the OVH
API, whose rights and keys are in
[values.yaml](../values/cert-manager/cert-manager-webhook-ovh/base/values.yaml).

[Change a value](external-secrets.md#change-a-value) gives the steps. The commands
below replace the one that creates the version.

### `authentik-secrets`

The version of the image is the `targetRevision` of
[authentik.yaml](../applications/authentik/authentik.yaml). The command asks for
the first password of `akadmin`:

```sh
{
  openssl rand -hex 32
  systemd-ask-password -n 'akadmin password:' | docker run --rm -i --entrypoint python ghcr.io/goauthentik/server:<version> -c 'from django.conf import settings; settings.configure(); from django.contrib.auth.hashers import make_password; print(make_password(input()))'
} | jq -Rn '{"secret-key": input, "bootstrap-password-hash": input}' | scw secret version create <secret-id> data=@/dev/stdin
```

### `google-login` and `github-login`

Each one comes from an OAuth client made at that provider, with the redirect URI
`https://auth.basget.io/source/oauth/callback/<google or github>/`:

```sh
{
  systemd-ask-password 'Client ID:'
  systemd-ask-password 'Client secret:'
} | jq -Rn '{"client-id": input, "client-secret": input}' | scw secret version create <secret-id> data=@/dev/stdin
```

### `oidc-<application>`

Its value is drawn at random. For a new application, first
[add the secret](external-secrets.md#add-a-secret) under `/authentik`:

```sh
openssl rand -hex 32 | jq -R '{"client-secret": .}' | scw secret version create <secret-id> data=@/dev/stdin
```

Its `ExternalSecret` goes in
[externalsecrets-oidc.yaml](../manifests/authentik/authentik/externalsecrets-oidc.yaml).
Envoy Gateway reads the Secret of authentik. An application that is its own client,
such as Argo CD, Bookjar or SFTPGo, has a second `ExternalSecret` in its namespace,
which reads the same entry.

### After a change

Reloader restarts the pods of authentik that read the value, and the worker then
applies it. It also restarts SFTPGo and Bookjar. For a client secret that authentik
shares with one of them, logins to that application fail until both hold the new
value, so [sync both `ExternalSecret`s](external-secrets.md#change-a-value) without
waiting for the hour.
