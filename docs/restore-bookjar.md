# Restoring Bookjar

Every write to the Bookjar database reaches the `bookjar-backups` bucket within
seconds, and stays recoverable for 30 days. How it works is in
[ARCHITECTURE.md](../ARCHITECTURE.md#sqlite-backups).

| What happened | Procedure |
| --- | --- |
| The database is corrupt | [Rebuild the database](#rebuild-the-database) |
| The volume cannot be used any more | [Replace the volume](#replace-the-volume) |
| Something was deleted by mistake | [Go back to a point in time](#go-back-to-a-point-in-time) |
| A new version damaged the library | [Undo a migration](#undo-a-migration) |
| The bucket is lost too | [Restore an exported file](#restore-an-exported-file) |

## Check the backup

Do this before any other procedure. It rebuilds the library from the bucket
alone, whether the application is running or not, and touches neither the volume
nor the bucket:

```sh
kubectl create job backup-check -n bookjar --from=cronjob/bookjar-backup-check
```

A few seconds later, read its log:

```sh
kubectl logs -n bookjar job/backup-check --all-containers
```

The backup is good when the log says `integrity check passed` and gives the
expected number of books, after `Livres restaurés`. If it gives an error or
another number instead, stop there: the volume may hold the only good copy. Then remove the job:

```sh
kubectl delete job backup-check -n bookjar
```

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
under the same version runs the same migration again. The version comes first.

**To go back to the previous version:**

1. Put the previous image tag back in
   [values.yaml](../values/bookjar/bookjar/base/values.yaml), and sync the
   `bookjar` Application. The pod then fails to start, because that version
   refuses a database newer than itself.
2. [Go back to a point in time](#go-back-to-a-point-in-time) before the upgrade.

**When a later version fixes the migration,** deploy it, then give it the copy the
application made just before migrating. Its path is in the application's log, on
the line `database copied before migration`. What was written since that copy is
lost:

```sh
kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar restore -db /var/lib/bookjar/bookjar.db /var/lib/bookjar/backups/bookjar-before-migration-v6.db
```

## Restore an exported file

This takes a full backup exported from the application's settings, and replaces
the whole library with it while the application runs:

```sh
kubectl exec -i -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar restore -db /var/lib/bookjar/bookjar.db - < bookjar.db
```

When the bucket is lost, the application needs a new one before it can start on
an empty volume.
