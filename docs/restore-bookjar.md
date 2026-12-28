# Restoring Bookjar

Every write to the Bookjar database reaches the `bookjar-backups` bucket within
seconds, and stays recoverable for 30 days. How it works is in
[ARCHITECTURE.md](../ARCHITECTURE.md#sqlite-backups).

| What happened | Procedure |
| --- | --- |
| The database is corrupt | [Rebuild the database](#rebuild-the-database) |
| The node is lost | [Free the volume of a lost node](#free-the-volume-of-a-lost-node) |
| The volume cannot be used any more | [Replace the volume](#replace-the-volume) |
| Something was deleted by mistake | [Go back to a point in time](#go-back-to-a-point-in-time) |
| A new version damaged the library | [Undo a migration](#undo-a-migration) |
| The namespace or the bucket is lost | [Start over from an exported file](#start-over-from-an-exported-file) |
| Someone must lose their access | [Close every session](#close-every-session) |
| The login fails on a phone, or authentik is down for long | [Go back to the password](#go-back-to-the-password) |

## Check the backup

Do this before any procedure that restores from the bucket. It rebuilds the library from the bucket
alone, whether the application is running or not, and touches neither the volume
nor the bucket:

```sh
kubectl create job backup-check -n bookjar --from=cronjob/bookjar-backup-check
```

Wait until the status is `Complete` or `Failed`, leave with Ctrl+C, then read the
log:

```sh
kubectl get job backup-check -n bookjar --watch
```

```sh
kubectl logs -n bookjar job/backup-check --all-containers
```

The backup is good when the log says `integrity check passed` and gives the
expected number of books, after `Livres restaurés`. If it gives an error or
another number instead, stop there: the volume may hold the only good copy. Then
remove the job:

```sh
kubectl delete job backup-check -n bookjar
```

## Free the volume of a lost node

Only one pod at a time can use the volume, and Kubernetes keeps the pod of an
unreachable node in `Terminating`: the new pod stays `Pending`.

1. Make sure the node is powered off. If it still runs, two servers would write to
   the same database.
2. Remove the old pod:

   ```sh
   kubectl delete pod -n bookjar -l app.kubernetes.io/component=app --force
   ```

Kubernetes can take another six minutes to detach the volume from the lost node.

## Rebuild the database

This replaces the database with the latest state of the bucket. The rest of the
volume, with the copies the application keeps in `backups/`, stays.

1. [Check the backup](#check-the-backup).
2. Restart the application on it:

   ```sh
   kubectl patch deployment bookjar -n bookjar --type json -p '[{"op": "replace", "path": "/spec/template/spec/initContainers/0/args", "value": ["restore", "-force", "/var/lib/bookjar/bookjar.db"]}]'
   ```

3. Sync the `bookjar` Application, to go back to the committed arguments.

## Replace the volume

Deleting the claim erases the volume for good, with the copies in `backups/`.
Only do it when the volume itself is unusable.

1. [Check the backup](#check-the-backup).
2. Delete the volume:

   ```sh
   kubectl delete deployment,pvc bookjar -n bookjar
   ```

3. Sync the `bookjar` Application. It restores the latest state by itself when it
   finds an empty volume.

While the bucket does not answer, the pod stays in `Init`. If the bucket answers
but holds no backup, the application starts on an empty library.

## Go back to a point in time

Everything written after the chosen time disappears from the application, but
stays in the bucket: restoring a later time brings it back.

1. [Check the backup](#check-the-backup).
2. Restart the application on the state it had at that time, in UTC:

   ```sh
   kubectl patch deployment bookjar -n bookjar --type json -p '[{"op": "replace", "path": "/spec/template/spec/initContainers/0/args", "value": ["restore", "-force", "-timestamp", "2030-01-31T18:00:00Z", "/var/lib/bookjar/bookjar.db"]}]'
   ```

3. Check the library, then sync the `bookjar` Application right away. Until that
   sync, any restart of the pod goes back to the chosen time again.

## Undo a migration

The application migrates its database when it starts, so restoring an older state
under the same version runs the same migration again. What to do depends on the
version that comes next.

### Go back to the previous version

1. [Check the backup](#check-the-backup) while the new version is still the
   deployed one: the check uses the same image, and the previous version refuses a
   database newer than itself.
2. Put the previous image tag back in
   [values.yaml](../values/bookjar/bookjar/base/values.yaml), and sync the
   `bookjar` Application. The pod then fails to start, for the same reason.
3. Follow steps 2 and 3 of [Go back to a point in time](#go-back-to-a-point-in-time),
   with a time before the upgrade.

### Move on to a version that fixes the migration

The application copies its database before each migration, to
`backups/bookjar-before-migration-v<schema>.db`, where `<schema>` is the number of
the schema it is leaving. The copy to restore is the one the bad version made. The
fix can make another one, of the damaged database.

1. Before deploying the fix, list the copies and note the path of the right one:

   ```sh
   kubectl debug -n bookjar -it --profile=restricted --image=docker.io/library/busybox:1.38 --target=app "$(kubectl get pod -n bookjar -l app.kubernetes.io/component=app -o name)" -- ls -l /proc/1/root/var/lib/bookjar/backups
   ```

2. Deploy the fixed version.
3. Restore the copy. The fixed version migrates it, and what was written since the
   copy is lost:

   ```sh
   kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar restore -db /var/lib/bookjar/bookjar.db "/var/lib/bookjar/backups/bookjar-before-migration-v<schema>.db"
   ```

## Restore an exported file

This takes a full backup exported from the application's settings, and replaces
the whole library with it while the application runs:

```sh
kubectl exec -i -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar restore -db /var/lib/bookjar/bookjar.db - < bookjar.db
```

## Start over from an exported file

After the loss of the namespace, the old bucket cannot be used again: Rook refuses
to give it to a new claim. The application starts empty on a new one.

1. Create the namespace and its two Secrets. The first one copies the client
   secret from authentik, the second the pull secret of WodTrack:

   ```sh
   kubectl create namespace bookjar
   ```

   ```sh
   kubectl get secret oidc-bookjar -n authentik -o json | jq '{apiVersion, kind, type, data, metadata: {name: .metadata.name}}' | kubectl create -n bookjar -f -
   ```

   ```sh
   kubectl get secret ghcr-pull -n wodtrack -o json | jq '{apiVersion, kind, type, data, metadata: {name: .metadata.name}}' | kubectl create -n bookjar -f -
   ```

2. Give the bucket a new name, the same one in both files: `bucketName` in
   [bucket-bookjar-backups.yaml](../manifests/bookjar/bookjar/bucket-bookjar-backups.yaml)
   and `bucket` in [values.yaml](../values/bookjar/bookjar/homelab/values.yaml).
3. Sync the `bookjar` Application.
4. [Restore the exported file](#restore-an-exported-file).

## Close every session

Removing someone from the `bookjar-users` group of authentik keeps them from
logging in again, but their open session lasts up to 400 days after its last
use. This closes every session, and the other users log in again:

```sh
kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar revoke-sessions -db /var/lib/bookjar/bookjar.db
```

## Go back to the password

Bookjar can ask for a single password instead of sending to authentik. Changing
the login logs every device out, and leaves the library as it is.

1. Choose a password of 12 characters at least. It replaces the one in the
   `bookjar` Secret, if there is one:

   ```sh
   systemd-ask-password -n "Bookjar password:" | kubectl create secret generic bookjar -n bookjar --from-file=AUTH_PASSWORD=/dev/stdin --dry-run=client -o yaml | kubectl apply -f -
   ```

2. Restart the application with it:

   ```sh
   kubectl patch deployment bookjar -n bookjar -p '{"spec":{"template":{"spec":{"containers":[{"name":"app","env":[{"name":"OIDC_ISSUER_URL","$patch":"delete"},{"name":"OIDC_CLIENT_ID","$patch":"delete"},{"name":"OIDC_CLIENT_SECRET","$patch":"delete"},{"name":"OIDC_REDIRECT_URL","$patch":"delete"},{"name":"OIDC_ALLOWED_GROUP","$patch":"delete"},{"name":"AUTH_PASSWORD","valueFrom":{"secretKeyRef":{"name":"bookjar","key":"AUTH_PASSWORD"}}}]}]}}}}'
   ```

The next sync of the `bookjar` Application goes back to authentik. To keep the
password, replace `oidc` under `app.auth` in
[values.yaml](../values/bookjar/bookjar/base/values.yaml) before it:

```yaml
app:
  auth:
    existingSecret:
      name: bookjar
```
