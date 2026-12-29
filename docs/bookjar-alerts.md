# Bookjar alerts

What each Bookjar alert sent to Discord means, and what to do about it. The rules are in
[alerting-bookjar.yaml](../manifests/monitoring/grafana/alerting-bookjar.yaml).

An alert repeats every 12 hours while its cause lasts, and a message says when it is
over. None of them can be sent when the cluster or its Internet access is down:
healthchecks.io [says it instead](../ARCHITECTURE.md#alerting).

The [general alerts](../manifests/monitoring/grafana/alerting-cluster.yaml) cover the
rest, such as a [volume that fills up](#volume-almost-full-or-volume-full). They leave out
what an alert below already announces, except *Pod restarting in a loop*, which can come
with *Bookjar is down*, or alone when Bookjar answers between two restarts.

## Bookjar is down

No pod of Bookjar has been ready for 10 minutes. Nobody can open it, except for what a
phone keeps on the device.

```sh
kubectl get deployment,pods -n bookjar
```

| What it shows | What to do |
| --- | --- |
| `0/0` on the Deployment | A [restoration](restore-bookjar.md#rebuild-the-database) stopped it, and did not start it again: `kubectl scale deployment bookjar -n bookjar --replicas=1` |
| No Deployment | Sync the `bookjar` Application |
| `ImagePullBackOff` or `ErrImagePull` | See [Bookjar image cannot be downloaded](#bookjar-image-cannot-be-downloaded) |
| `Init` | The volume is empty and the bucket does not answer, see [Bookjar is no longer backed up](#bookjar-is-no-longer-backed-up) |
| `Pending`, or `Terminating` beside it | The node is lost: [free its volume](restore-bookjar.md#free-the-volume-of-a-lost-node) |
| `CrashLoopBackOff` or `Error` | `kubectl logs -n bookjar deploy/bookjar --all-containers --previous`, then the table of [Bookjar error](#bookjar-error) |

## Bookjar error

The application, or the weekly check of its backup, wrote an error in its log. The
message names the container: `app` for the application, `check` or `restore` for a job
or a start.

1. Read the errors, in Grafana under *Explore*, *Loki*:

   ```logql
   {namespace="bookjar", container!~"backup|restic"} |~ "level=ERROR|Error: |panic" != "context canceled"
   ```

2. Act on what the line says:

   | Line | Meaning |
   | --- | --- |
   | `internal error` with `database or disk is full` | The volume is full: [raise its size](#volume-almost-full-or-volume-full) |
   | `internal error` with `malformed` or `disk I/O error` | The database is damaged: [rebuild it](restore-bookjar.md#rebuild-the-database) |
   | `check-backup` with `holds no book` | The backup can be read, but is empty. This is normal while nobody has added a book, or after [starting over](restore-bookjar.md#start-over-with-empty-libraries). Otherwise, compare with the application before anything else |
   | `check-backup` with `the backup is stale` | The replication stopped without an error, or the application has been down for two days. Restart it: `kubectl rollout restart deployment/bookjar -n bookjar`, then [check the backup](restore-bookjar.md#check-the-backup) again |
   | `no login is configured` in `check` | The image is older than 0.1.0-rc10 and [cannot check the backup](restore-bookjar.md#go-back-to-the-previous-version) |
   | `check-backup` with another text | The backup cannot be restored: see [Bookjar backup not checked for 8 days](#bookjar-backup-not-checked-for-8-days) |
   | `Error:` in `restore` | The bucket does not answer, or holds nothing that can be restored. In a start on an empty volume, the application waits for it |
   | `login not started` or `login not completed` | Nobody can log in, usually because authentik does not answer |
   | `fatal` in `app` | The application does not start. The text gives the setting or the file at fault |

Any other `internal error` is a bug: someone saw "erreur interne" on their phone. Open
an issue in the Bookjar repository with the line.

## Bookjar is no longer backed up

Litestream has not been able to write to the `bookjar-backups` bucket for 15 minutes in
a row.
The application works and nothing is lost, but what is written meanwhile exists on the
volume only.

1. Check the object store. A `HEALTH_WARN` alone does not stop it:

   ```sh
   kubectl get cephcluster,cephobjectstore -n rook-ceph
   ```

2. Read the error:

   ```sh
   kubectl logs -n bookjar deploy/bookjar -c backup --tail=20
   ```

Litestream catches up by itself once the bucket answers, and logs `replica sync
recovered`. Until then, do not delete the volume or the pod's node.

## Bookjar finds no books

Either the BnF failed more than four searches in an hour, or it answers in a format that
Bookjar cannot read. Scanned books stay in the list without their record. They can be
typed by hand, and nothing that was entered is lost.

The alert ends once the BnF has answered for a scanned book. Bookjar tries again less and
less often, down to every 12 hours. To ask at once, open the book in the list of scans
and tap **Réessayer**. When the book was removed from the list meanwhile, the alert ends
13 hours after the last failure.

- **Without "in a format Bookjar cannot read"**: the BnF is down or very slow. Wait,
  the scanned books are looked up again by themselves. If <https://catalogue.bnf.fr>
  works in a browser at home for more than a few hours of alerts, the BnF may be
  blocking the address of the house.
- **With it**: waiting does not help, Bookjar has to be fixed. Open an issue in its
  repository with the line that says `unexpected format`:

  ```logql
  {namespace="bookjar", container="app"} |= "BnF" |= "level=WARN"
  ```

## Volume almost full, or Volume full

These two are general alerts, sent for `bookjar/bookjar` when its volume is more than
85%, then 95% full. Once it is full, nothing can be saved, neither a book nor a review.

1. Raise `app.storage.size` in
   [values.yaml](../values/bookjar/bookjar/homelab/values.yaml), and sync the
   `bookjar` Application. The volume grows without a restart, and cannot shrink.
2. Find out why. A library of a thousand books takes less than 500 MB, copies
   included. When the bucket does not answer, the database's log grows instead.

## Bookjar image cannot be downloaded

The registry refused to give an image to the cluster three times in half an hour. The
application that runs goes on, but it would not start on another node: on the day a node
stops, Bookjar stops too. A registry that is only down does not raise this alert.

1. See which image, and why:

   ```sh
   kubectl get events -n bookjar --field-selector reason=Failed
   ```

2. On `ghcr.io`, the token expired or lost its scope.
   [Renew it](restore-bookjar.md#renew-the-token-that-downloads-the-image).
3. On `docker.io`, the image of Litestream was removed or made private: look for another
   version of it.

## Bookjar backup not checked for 8 days

Every Sunday at 04:00 UTC, a job rebuilds the libraries from the bucket and counts what
they hold. No check has succeeded for 8 days, so nothing proves that the backup can be
restored. The application itself is not affected.

1. Run the check by hand, and read its log:
   [Check the backup](restore-bookjar.md#check-the-backup).
2. If it passes, the alert ends within ten minutes.
3. If it says `holds no book`, the backup works but the libraries are empty: see
   [Bookjar error](#bookjar-error). The alert goes on until a book is added and a check
   passes.
4. If it fails for another reason, the volume may hold the only good copy: do not delete it, and have each
   person [export their library](restore-bookjar.md#export-a-library-by-hand) right away.
5. If it never starts, `kubectl describe` on its pod says why: a tag that does not exist,
   no room on the nodes. A refused image has
   [its own alert](#bookjar-image-cannot-be-downloaded).

The same alert fires when Grafana cannot read Loki for an hour. The check then passes,
but the alerts above no longer see anything: look at the pods of the `monitoring`
namespace.
