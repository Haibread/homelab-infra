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
| The namespace or the bucket is lost | [Start over from an exported file](#start-over-from-an-exported-file), or from the [off-site backup](restore-offsite.md#restore-bookjar) |
| Someone must lose their access | [Close the sessions of an account](#close-the-sessions-of-an-account) |
| Nobody new can log in: "Ton compte n'est pas encore prêt" | [Give a library to an account](#give-a-library-to-an-account) |
| Everyone has to start again with an empty library | [Start over with empty libraries](#start-over-with-empty-libraries) |
| Someone finds an empty library | [Give a library to an account](#give-a-library-to-an-account) |
| The login fails on a phone, or authentik is down for long | [Go back to the password](#go-back-to-the-password) |
| The image cannot be downloaded any more | [Renew the token](#renew-the-token-that-downloads-the-image) |

## What the backup does not cover

The bucket and the volume live in the same Ceph cluster. The backup covers a lost
volume, a bad migration or a mistake. For the loss of Ceph, of the house or of the
namespace, the way back is the [off-site backup](restore-offsite.md#restore-bookjar), made
every night. For a mistake noticed after 30 days, it is a file
[exported by hand](#export-a-library-by-hand), and what is not in it is lost.

## Export a library by hand

Each person exports their own library, from their phone or a computer: in Bookjar, the
gear of the library, **Exporter**, **Sauvegarde complète**. The file holds everything
they entered and the covers. Keep it away from the cluster: a computer, a USB key. Do it
every month, and after adding many books.

[Restore an exported file](#restore-an-exported-file) puts it back.

## Check the backup

A job does it every week, and [an alert](bookjar-alerts.md#bookjar-backup-not-checked-for-8-days)
says when none has passed for 8 days. Do it too before any procedure that restores from
the bucket. It rebuilds the libraries from the bucket alone, whether the application is
running or not, and touches neither the volume nor the bucket:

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

The backup is good when the last line says `backup check passed` with the expected
numbers of `books`, `ratings` and `reviews`. The lines before it give them for each
library. Look at the three of them: a bad migration can empty the reviews and leave the
books. If the log gives an error or other numbers instead, stop there: the volume may
hold the only good copy. Then remove the job:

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
2. Stop the application. It stays down until step 5:

   ```sh
   kubectl scale deployment bookjar -n bookjar --replicas=0
   ```

3. Restore. The job waits for the pod of the application to be gone, rehearses the
   restoration beside the database, then replaces it:

   ```sh
   kubectl create job restore -n bookjar --from=cronjob/bookjar-restore
   ```

   ```sh
   kubectl get job restore -n bookjar --watch
   ```

4. Once its status is `Complete`, remove it. If it is `Failed`, `kubectl logs -n bookjar
   job/restore --all-containers` says why, and the database is as it was unless the
   `rehearse` step had passed. In that case, the application fills the empty volume with
   the latest state of the bucket when it starts:

   ```sh
   kubectl delete job restore -n bookjar
   ```

5. Start the application:

   ```sh
   kubectl scale deployment bookjar -n bookjar --replicas=1
   ```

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

Follow [Rebuild the database](#rebuild-the-database), but create the job of step 3 with
the chosen time, in UTC:

```sh
kubectl create job restore -n bookjar --from=cronjob/bookjar-restore --dry-run=client -o json | jq '(.spec.template.spec | .initContainers[0], .containers[0]).args |= [.[0], "-timestamp", "2030-01-31T18:00:00Z"] + .[1:]' | kubectl create -f -
```

Then:

1. Check the libraries:

   ```sh
   kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar accounts -db /var/lib/bookjar/bookjar.db
   ```

   A library listed as `(sans compte)` had no account at that time:
   [give it to its account](#give-a-library-to-an-account).
2. The sessions of that time are back too, those closed since included. Close them
   all, and everyone logs in again:

   ```sh
   kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar revoke-sessions -db /var/lib/bookjar/bookjar.db
   ```

## Undo a migration

The application migrates its database when it starts, so restoring an older state
under the same version runs the same migration again. What to do depends on the
version that comes next.

### Go back to the previous version

1. [Check the backup](#check-the-backup) while the new version is still the
   deployed one: the check uses the same image, and the previous version refuses a
   database newer than itself. An image older than 0.1.0-rc10 cannot check the backup at
   all: the weekly check fails and raises
   [an alert](bookjar-alerts.md#bookjar-error) each time, until a newer one is back.
2. Put the previous image tag back in
   [values.yaml](../values/bookjar/bookjar/base/values.yaml), and sync the
   `bookjar` Application. The pod then fails to start, for the same reason.
3. [Go back to a point in time](#go-back-to-a-point-in-time) before the upgrade. The
   check of the backup is already done. A version without accounts has neither the
   `accounts` command nor libraries to give: check the number of books in the
   application instead.

### Move on to a version that fixes the migration

This only works when the new version corrects the faulty migration itself. The copy dates
from before that migration, so restoring it runs the migration again: a version that
leaves it as it is, and only adds another one after it, damages the library the same way.
In that case, [go back to the previous version](#go-back-to-the-previous-version).

The application copies its database before each migration, to
`backups/bookjar-before-migration-v<schema>.db`, where `<schema>` is the number of
the schema it is leaving. The copy to restore is the one the bad version made. The
fix can make another one, of the damaged database.

1. Before deploying the fix, list the copies and note the path of the right one:

   ```sh
   kubectl debug -n bookjar -it --profile=restricted --image=docker.io/library/busybox:1.38 --target=app "$(kubectl get pod -n bookjar -l app.kubernetes.io/component=app -o name)" -- ls -l /proc/1/root/var/lib/bookjar/backups
   ```

2. Deploy the fixed version.
3. Restore the copy, for every account at once. The fixed version migrates it, and
   what was written since the copy is lost:

   ```sh
   kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar restore -db /var/lib/bookjar/bookjar.db -all "/var/lib/bookjar/backups/bookjar-before-migration-v<schema>.db"
   ```

4. Compare the numbers of ratings (`notes`) and reviews (`avis`) it prints with those
   expected, not only the number of books. If the list has a library `(sans compte)`,
   the copy dates from before the accounts:
   [give it to its account](#give-a-library-to-an-account).

## Restore an exported file

This takes a full backup exported from the application's settings, and replaces
the library of one account with it while the application runs. An export holds the
library of the account that made it, and does not say which.

1. Find the number of the account:

   ```sh
   kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar accounts -db /var/lib/bookjar/bookjar.db
   ```

2. Restore the file for it:

   ```sh
   kubectl exec -i -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar restore -db /var/lib/bookjar/bookjar.db -account <number> - < bookjar.db
   ```

## Start over from an exported file

After the loss of the namespace, the old bucket cannot be used again: Rook refuses
to give it to a new claim. The application starts empty on a new one.

1. Give the bucket a new name, the same one in both files: `bucketName` in
   [bucket-bookjar-backups.yaml](../manifests/bookjar/bookjar/bucket-bookjar-backups.yaml)
   and `bucket` in [values.yaml](../values/bookjar/bookjar/homelab/values.yaml).
2. Sync the `bookjar` Application.
3. Have each person log in to Bookjar once, which creates their account with an empty
   library.
4. [Restore each exported file](#restore-an-exported-file) for the account of the
   person who made it.

## Start over with empty libraries

This removes every account and library from the application while it runs. Everyone
logs in again and gets an empty library at once.

1. Make an empty database, `vide.db`, as the
   [Bookjar README](https://github.com/Haibread/bookjar/blob/main/app/README.md#repartir-dune-base-vide)
   says.
2. Replace the database with it:

   ```sh
   kubectl exec -i -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar restore -db /var/lib/bookjar/bookjar.db -all - < vide.db
   ```

3. Note the path it prints after `Copie de l'état précédent`: the previous database
   stays there, on the volume, until three more restores have pushed it out.

The backup goes on from there: the bucket holds the new state, and its latest version
never brings the old one back. Until 30 days have passed,
[a point in time](#go-back-to-a-point-in-time) still does.

To give someone their old library back, find the number of their account, then restore
it from the copy without touching the others:

```sh
kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar restore -db /var/lib/bookjar/bookjar.db -account <number> <copy>
```

## Give a library to an account

Bookjar recognises an authentik user by the `sub` of its token. A library that is
in use but has no account waits until it is given to one: this is the case of the
library of a version without accounts. Until then, no new account can open.
Someone whose authentik user was deleted and created again has another `sub`, and
finds an empty library.

1. List the accounts and the libraries:

   ```sh
   kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar accounts -db /var/lib/bookjar/bookjar.db
   ```

2. Give the library to its owner. If they have tried to log in, they are in the list:

   ```sh
   kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar assign-library -db /var/lib/bookjar/bookjar.db -library <library> -account <account>
   ```

   Otherwise, read their `sub` in the authentik admin interface, under
   *Applications*, *Providers*, `bookjar`, *Preview*, once the user is selected
   there:

   ```sh
   kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar assign-library -db /var/lib/bookjar/bookjar.db -library <library> -subject <sub>
   ```

3. Check the name and the number of books in the list it prints. With a `sub`, the
   name shows after the first login. To correct a mistake, run the command again with
   the right account.

An account whose library holds something is refused: its books would be lost.

## Close the sessions of an account

Bookjar closes by itself the sessions of someone who
[lost their access](access.md#take-access-away). This closes them at once, with the
number of the account that `bookjar accounts` gives:

```sh
kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar revoke-sessions -db /var/lib/bookjar/bookjar.db -account <number>
```

Without `-account`, it closes the sessions of everyone. For a lost phone, close the
sessions of the person in authentik too: while one is open on the phone, it logs in to
Bookjar again without a prompt.

## Go back to the password

Bookjar can ask for a single password instead of sending to authentik. Whoever has
it opens one library, and the others cannot be opened meanwhile. Changing the login
logs every device out, and deletes nothing.

1. Choose a password of 12 characters at least. It replaces the one in the
   `bookjar` Secret, if there is one:

   ```sh
   systemd-ask-password -n "Bookjar password:" | kubectl create secret generic bookjar -n bookjar --from-file=AUTH_PASSWORD=/dev/stdin --dry-run=client -o yaml | kubectl apply -f -
   ```

2. Restart the application with it:

   ```sh
   kubectl patch deployment bookjar -n bookjar -p '{"spec":{"template":{"spec":{"containers":[{"name":"app","env":[{"name":"OIDC_ISSUER_URL","$patch":"delete"},{"name":"OIDC_CLIENT_ID","$patch":"delete"},{"name":"OIDC_CLIENT_SECRET","$patch":"delete"},{"name":"OIDC_REDIRECT_URL","$patch":"delete"},{"name":"OIDC_ALLOWED_GROUP","$patch":"delete"},{"name":"AUTH_PASSWORD","valueFrom":{"secretKeyRef":{"name":"bookjar","key":"AUTH_PASSWORD"}}}]}]}}}}'
   ```

3. The password opens an empty library. Give it the one to use, whose number
   `bookjar accounts` gives:

   ```sh
   kubectl exec -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar assign-library -db /var/lib/bookjar/bookjar.db -library <library> -local
   ```

The next sync of the `bookjar` Application goes back to authentik.
[Give the library back to its account](#give-a-library-to-an-account) then: its owner
cannot log in before that. To keep the
password, replace `oidc` under `app.auth` in
[values.yaml](../values/bookjar/bookjar/base/values.yaml) before it:

```yaml
app:
  auth:
    existingSecret:
      name: bookjar
```

## Renew the token that downloads the image

The image is private. The cluster downloads it with a GitHub token, in the `ghcr-pull`
Secret of the `bookjar` and `wodtrack` namespaces. The expiry date is on
<https://github.com/settings/tokens>, and GitHub sends an email before it. The weekly
check of the backup asks for the image again each time, so an expired token raises
[an alert](bookjar-alerts.md#bookjar-image-cannot-be-downloaded) within a week.

1. On that page, open the token and choose **Regenerate token**. Its only scope is
   `read:packages`.
2. Put it in Scaleway, in the entry `/wodtrack/ghcr-pull` that both namespaces read.
   [Change a value](external-secrets.md#change-a-value) gives the steps, and this
   replaces the command that creates the version:

   ```sh
   systemd-ask-password -n "GitHub token:" | jq -Rs '{".dockerconfigjson": ({auths: {"ghcr.io": {auth: ("Haibread:" + . | @base64)}}} | tojson)}' | scw secret version create <secret-id> data=@/dev/stdin
   ```

3. [Check the backup](#check-the-backup), which downloads the image with the new token.
