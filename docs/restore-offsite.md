# Restoring from the off-site backups

Every night, the databases and the volumes of the applications go to a bucket outside
the site. How far back they go is the `retain` of each `ReplicationSource`. How it works is
in [ARCHITECTURE.md](../ARCHITECTURE.md#off-site-backups).

These backups are up to a day old. While Ceph works, start with those it holds:
[authentik](restore-authentik.md), [Bookjar](restore-bookjar.md).

| What happened | Procedure |
| --- | --- |
| Nothing: test that a backup can be restored | [Read a backup](#read-a-backup), then check it |
| A database is lost | [Restore a database](#restore-a-database) |
| Bookjar is lost | [Restore Bookjar](#restore-bookjar) |
| Another application is lost, such as Radarr or Plex | [Restore an application](#restore-an-application) |
| The cluster or Ceph is lost | [Start over on a new cluster](#start-over-on-a-new-cluster) |
| A backup does not move forward | [Unblock a backup](#unblock-a-backup) |
| A key leaked | [Replace a key](#replace-a-key) |
| Backups were deleted | [Bring deleted backups back](#bring-deleted-backups-back) |

The commands are for bash or zsh. Each procedure uses the variables of the steps before
it, so stay in the same terminal.

## Read a backup

This downloads a backup to a new volume, and touches nothing else.

1. Choose the backup. `NAME` is the name of a `ReplicationSource` of the namespace,
   which `kubectl get replicationsource -A` lists:

   ```sh
   NS=authentik
   NAME=authentik-pg
   ```

2. Start the download. To go back further than the latest backup, uncomment
   `restoreAsOf`: the last backup before that time is taken.

   ```sh
   MOVER="$(kubectl get replicationsource "$NAME" -n "$NS" -o json | jq -c .spec.restic.moverSecurityContext)"
   SIZE="$(kubectl get pvc -n "$NS" "$(kubectl get replicationsource "$NAME" -n "$NS" -o jsonpath='{.spec.sourcePVC}')" -o jsonpath='{.status.capacity.storage}')"
   kubectl create -f - <<EOF
   apiVersion: volsync.backube/v1alpha1
   kind: ReplicationDestination
   metadata:
     name: offsite-read
     namespace: $NS
   spec:
     trigger:
       manual: once
     restic:
       repository: offsite-$NAME
       # restoreAsOf: "2030-01-31T18:00:00Z"
       copyMethod: Direct
       capacity: $SIZE
       accessModes:
         - ReadWriteOnce
       moverSecurityContext: $MOVER
   EOF
   ```

3. Wait for it. `Successful` alone is not enough: without any backup to restore, it
   also succeeds, and the log says `No eligible snapshots found`.

   ```sh
   kubectl wait replicationdestination offsite-read -n "$NS" --for=jsonpath='{.status.latestMoverStatus.result}'=Successful --timeout=1h
   ```

   ```sh
   kubectl get replicationdestination offsite-read -n "$NS" -o jsonpath='{.status.latestMoverStatus.logs}'
   ```

The data is in the volume `volsync-offsite-read-dest`. Once done with it, this removes
both:

```sh
kubectl delete replicationdestination offsite-read -n "$NS"
```

## Check a database

1. [Read the backup](#read-a-backup) of the database.
2. Start an empty database next to the real one:

   ```sh
   IMAGE="$(kubectl get cronjob "$NAME-dump" -n "$NS" -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[0].image}')"
   kubectl create -f - <<EOF
   apiVersion: postgresql.cnpg.io/v1
   kind: Cluster
   metadata:
     name: offsite-check
     namespace: $NS
   spec:
     instances: 1
     imageName: $IMAGE
     storage:
       size: 5Gi
   EOF
   ```

   ```sh
   kubectl wait cluster.postgresql.cnpg.io offsite-check -n "$NS" --for=condition=Ready --timeout=10m
   ```

3. Load the backup into it:

   ```sh
   load_dump() {
     kubectl create -f - <<EOF
   apiVersion: batch/v1
   kind: Job
   metadata:
     name: offsite-load
     namespace: $NS
   spec:
     backoffLimit: 0
     template:
       spec:
         automountServiceAccountToken: false
         restartPolicy: Never
         securityContext:
           fsGroup: 26
           runAsGroup: 26
           runAsNonRoot: true
           runAsUser: 26
           seccompProfile:
             type: RuntimeDefault
         containers:
           - name: load
             image: $IMAGE
             command:
               - /bin/sh
               - -ec
               - pg_restore --no-owner --exit-on-error --dbname="\$URI" /dump/app.dump
             env:
               - name: URI
                 valueFrom:
                   secretKeyRef:
                     name: $1-app
                     key: uri
             securityContext:
               allowPrivilegeEscalation: false
               capabilities:
                 drop:
                   - ALL
             volumeMounts:
               - name: dump
                 mountPath: /dump
         volumes:
           - name: dump
             persistentVolumeClaim:
               claimName: volsync-offsite-read-dest
   EOF
     kubectl wait job offsite-load -n "$NS" --for=condition=Complete --timeout=10m && kubectl delete job offsite-load -n "$NS"
   }
   ```

   ```sh
   load_dump offsite-check
   ```

   If it does not end, `kubectl logs -n "$NS" job/offsite-load` says why.

4. Compare it with the real database. The largest tables should have about the same
   number of rows in both:

   ```sh
   for cluster in "$NAME" offsite-check; do
     pod="$(kubectl get pod -n "$NS" -l "cnpg.io/cluster=$cluster,cnpg.io/instanceRole=primary" -o name)"
     kubectl exec -n "$NS" "$pod" -c postgres -- psql app -c 'analyze' -c 'select relname, reltuples::bigint as rows from pg_class where relkind = $$r$$ order by reltuples desc limit 10'
   done
   ```

5. Remove it, along with the downloaded backup:

   ```sh
   kubectl delete cluster.postgresql.cnpg.io offsite-check -n "$NS"
   kubectl delete replicationdestination offsite-read -n "$NS"
   ```

## Restore a database

This replaces the whole content of the database.

1. [Check the backup](#check-a-database), without the last step.
2. Stop the application, whose name `kubectl get deployment -n "$NS"` gives. For
   example, for authentik:

   ```sh
   kubectl scale deployment authentik-server authentik-worker -n "$NS" --replicas 0
   ```

3. Empty the database, and load the backup:

   ```sh
   kubectl exec -n "$NS" "$(kubectl get pod -n "$NS" -l "cnpg.io/cluster=$NAME,cnpg.io/instanceRole=primary" -o name)" -c postgres -- psql -v ON_ERROR_STOP=1 -c 'drop database app with (force)' -c 'create database app owner app'
   ```

   ```sh
   load_dump "$NAME"
   ```

4. Sync the Application in Argo CD, which starts it again.
5. Once it works, do the last step of [the check](#check-a-database).

## Restore Bookjar

1. [Read the backup](#read-a-backup), with `NS=bookjar` and `NAME=bookjar`.
2. Open the volume in a pod:

   ```sh
   kubectl create -f - <<'EOF'
   apiVersion: v1
   kind: Pod
   metadata:
     name: offsite-read
     namespace: bookjar
   spec:
     automountServiceAccountToken: false
     securityContext:
       fsGroup: 65532
       runAsGroup: 65532
       runAsNonRoot: true
       runAsUser: 65532
       seccompProfile:
         type: RuntimeDefault
     containers:
       - name: read
         image: docker.io/library/python:3.14-alpine
         command:
           - sleep
           - "3600"
         securityContext:
           allowPrivilegeEscalation: false
           capabilities:
             drop:
               - ALL
         volumeMounts:
           - name: data
             mountPath: /data
     volumes:
       - name: data
         persistentVolumeClaim:
           claimName: volsync-offsite-read-dest
   EOF
   kubectl wait pod offsite-read -n bookjar --for=condition=Ready --timeout=5m
   ```

3. Check the database, and gather it into a single file. It prints `ok`, then the number
   of rows of each table:

   ```sh
   kubectl exec -i -n bookjar offsite-read -- python3 - <<'EOF'
   import sqlite3
   source = sqlite3.connect("/data/bookjar.db")
   print(source.execute("pragma integrity_check").fetchone()[0])
   for (table,) in source.execute("select name from sqlite_master where type = 'table' order by name").fetchall():
       print(table, source.execute(f'select count(*) from "{table}"').fetchone()[0])
   source.execute("vacuum into '/data/offsite.db'")
   EOF
   ```

   To only test the backup, stop there and go to the last step.

4. Replace every account and library of the running application with it:

   ```sh
   DIR="$(mktemp -d)"
   kubectl exec -n bookjar offsite-read -- cat /data/offsite.db > "$DIR/offsite.db"
   kubectl exec -i -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar restore -db /var/lib/bookjar/bookjar.db -all - < "$DIR/offsite.db"
   rm -r "$DIR"
   ```

5. Remove the pod and the downloaded backup:

   ```sh
   kubectl delete pod offsite-read -n bookjar
   kubectl delete replicationdestination offsite-read -n bookjar
   ```

## Restore an application

This puts the volume of an application back as it was, and removes what was added since.
It is for the applications without a procedure of their own above.

1. Choose the backup, as in [Read a backup](#read-a-backup). To only test it, follow that
   procedure instead, which leaves the application alone.

   ```sh
   NS=media-management
   NAME=radarr
   ```

2. Stop the application. `kubectl get deployment,statefulset -n "$NS"` gives its name:

   ```sh
   kubectl scale deployment radarr -n "$NS" --replicas 0
   ```

3. Wait until no pod uses the volume. This must print `Used By:  <none>`:

   ```sh
   PVC="$(kubectl get replicationsource "$NAME" -n "$NS" -o jsonpath='{.spec.sourcePVC}')"
   kubectl describe pvc "$PVC" -n "$NS" | grep 'Used By'
   ```

4. Restore. To go back further than the latest backup, uncomment `restoreAsOf`:

   ```sh
   MOVER="$(kubectl get replicationsource "$NAME" -n "$NS" -o json | jq -c .spec.restic.moverSecurityContext)"
   kubectl create -f - <<EOF
   apiVersion: volsync.backube/v1alpha1
   kind: ReplicationDestination
   metadata:
     name: offsite-restore
     namespace: $NS
   spec:
     trigger:
       manual: once
     restic:
       repository: offsite-$NAME
       # restoreAsOf: "2030-01-31T18:00:00Z"
       destinationPVC: $PVC
       copyMethod: Direct
       enableFileDeletion: true
       moverSecurityContext: $MOVER
   EOF
   kubectl wait replicationdestination offsite-restore -n "$NS" --for=jsonpath='{.status.latestMoverStatus.result}'=Successful --timeout=6h
   kubectl get replicationdestination offsite-restore -n "$NS" -o jsonpath='{.status.latestMoverStatus.logs}'
   ```

   The log must name a snapshot. With `No eligible snapshots found`, nothing was restored.

5. Remove the restoration, then sync the Application in Argo CD, which starts it again:

   ```sh
   kubectl delete replicationdestination offsite-restore -n "$NS"
   ```

## Start over on a new cluster

1. Install Ceph, the CloudNativePG operator and VolSync from this repository, then
   External Secrets Operator once it has [its API key](external-secrets.md#create-the-api-key).
2. Create the namespaces and the Secrets made by hand, then sync the applications. They
   start empty.
3. [Give the cluster its keys](#give-the-cluster-its-keys). The restic password comes from
   Secret Manager.
4. Restore each database, Bookjar and the other applications as above, **with
   `restoreAsOf` set to a time before the loss**. VolSync makes a backup as soon as it has its key, so the latest one is that
   of the empty application.

## Set up the bucket

These commands use the [Scaleway CLI](https://github.com/scaleway/scaleway-cli), logged in
as the owner of the organization.

1. Choose the name of the bucket, and the existing project it goes to. This must print one
   identifier:

   ```sh
   BUCKET=<bucket>
   PROJECT_NAME=<project>
   PROJECT="$(scw account project list name="$PROJECT_NAME" -o json | jq -r --arg name "$PROJECT_NAME" '.[] | select(.name == $name) | .id')"
   echo "$PROJECT"
   ```

   An identity with full rights on this project can remove the policy that protects the
   bucket, then erase it: no key of that kind may exist, except the owner's. The keys of the
   cluster can also reach the other buckets of the project, unless they have a policy of
   their own.

2. Create the bucket, which keeps every version of its objects:

   ```sh
   scw object bucket create "$BUCKET" enable-versioning=true project-id="$PROJECT" region=fr-par
   ```

3. Remove the versions that have been hidden for 30 days, and the uploads that never
   ended:

   ```sh
   DIR="$(mktemp -d)"
   cat > "$DIR/lifecycle.json" <<'EOF'
   {
     "Rules": [
       {
         "ID": "remove-hidden-versions",
         "Status": "Enabled",
         "Filter": {"Prefix": ""},
         "NoncurrentVersionExpiration": {"NoncurrentDays": 30},
         "Expiration": {"ExpiredObjectDeleteMarker": true},
         "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 7}
       }
     ]
   }
   EOF
   scw object bucket-lifecycle create "$BUCKET" lifecycle-configuration="$DIR/lifecycle.json" project-id="$PROJECT" region=fr-par
   ```

   ```sh
   scw object bucket-lifecycle get "$BUCKET" project-id="$PROJECT" region=fr-par
   ```

4. Generate the restic password, straight into Scaleway Secret Manager. Do it only once: a
   new password does not read the existing backups, and nothing reads them without it.

   ```sh
   SECRET="$(scw secret secret create project-id="$PROJECT" path=/offsite-backups name=restic-password type=key_value protected=true region=fr-par -o json | jq -r '.id // empty')"
   [ -n "$SECRET" ] && openssl rand -base64 32 | jq -R '{RESTIC_PASSWORD: .}' | scw secret version create "$SECRET" data=@/dev/stdin region=fr-par
   ```

   Whoever gets into the Scaleway account has both the backups and the password that reads
   them.

5. [Give the cluster its keys](#give-the-cluster-its-keys).

## Give the cluster its keys

Do this after the setup, and each time a backup is added. It needs `BUCKET` and
`PROJECT` from the [setup](#set-up-the-bucket), and only creates what is missing. The
Applications have to be synced first: it reads the list of backups from the cluster.

1. Create an identity for each namespace:

   ```sh
   kubectl get replicationsource -A -o json | jq -r '[.items[].metadata.namespace] | unique[]' | while read -r ns; do
     [ -n "$(scw iam application list name="backups-$ns" -o json < /dev/null | jq -r --arg n "backups-$ns" '.[] | select(.name == $n) | .id')" ] && continue
     app="$(scw iam application create name="backups-$ns" -o json < /dev/null | jq -r '.id // empty')"
     [ -n "$app" ] || { echo "$ns: no identity created"; continue; }
     scw iam policy create name="backups-$ns" application-id="$app" rules.0.project-ids.0="$PROJECT" rules.0.permission-set-names.0=ObjectStorageBucketsRead rules.0.permission-set-names.1=ObjectStorageObjectsRead rules.0.permission-set-names.2=ObjectStorageObjectsWrite rules.0.permission-set-names.3=ObjectStorageObjectsDelete < /dev/null
   done
   ```

2. Limit each one to its own prefix, without the permission to destroy a version. What
   the policy does not allow is refused. Scaleway takes 10 statements at most, so this
   covers up to 8 namespaces:

   ```sh
   OWNER="$(scw iam api-key get "$(scw config get access-key)" -o json | jq -r '(.APIKey // .).user_id // empty')"
   DIR="$(mktemp -d)"
   scw iam application list -o json | jq --arg bucket "$BUCKET" --arg owner "$OWNER" '{
     Version: "2023-04-17",
     Id: "backups",
     Statement: ([{
       Sid: "owner",
       Effect: "Allow",
       Principal: {SCW: "user_id:\($owner)"},
       Action: "*",
       Resource: [$bucket, "\($bucket)/*"]
     }, {
       Sid: "list",
       Effect: "Allow",
       Principal: {SCW: map(select(.name | startswith("backups-")) | "application_id:\(.id)")},
       Action: ["s3:ListBucket", "s3:GetBucketLocation"],
       Resource: $bucket
     }] + (map(select(.name | startswith("backups-")) | (.name | ltrimstr("backups-")) as $ns | {
       Sid: "\($ns) objects",
       Effect: "Allow",
       Principal: {SCW: "application_id:\(.id)"},
       Action: ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"],
       Resource: "\($bucket)/\($ns)/*"
     })))
   }' > "$DIR/policy.json"
   if [ -n "$OWNER" ]; then
     scw object bucket-policy create "$BUCKET" policy="$DIR/policy.json" project-id="$PROJECT" region=fr-par
   else
     echo "no owner found, policy not applied: scw must use a key of the owner"
   fi
   ```

3. Create the missing Secrets, with the restic password of Secret Manager. Neither the
   password nor the keys are shown:

   ```sh
   RESTIC_PASSWORD="$(scw secret version access-by-path secret-path=/offsite-backups secret-name=restic-password revision=latest_enabled project-id="$PROJECT" region=fr-par -o json | jq -r '.data | @base64d | fromjson | .RESTIC_PASSWORD // empty')"
   kubectl get replicationsource -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv' | while read -r ns name; do
     kubectl get secret "offsite-$name" -n "$ns" > /dev/null 2>&1 < /dev/null && continue
     app="$(scw iam application list name="backups-$ns" -o json < /dev/null | jq -r --arg n "backups-$ns" '.[] | select(.name == $n) | .id')"
     [ -n "$app" ] && [ -n "$RESTIC_PASSWORD" ] || { echo "$ns/$name: no identity or no password, nothing created"; continue; }
     key="$(scw iam api-key create application-id="$app" default-project-id="$PROJECT" description="$ns/$name" -o json < /dev/null)"
     [ -n "$(printf '%s' "$key" | jq -r '.secret_key // empty')" ] || { echo "$ns/$name: no key, nothing created"; continue; }
     printf '%s' "$key" |
       RESTIC_PASSWORD="$RESTIC_PASSWORD" jq -r --arg repository "s3:https://s3.fr-par.scw.cloud/$BUCKET/$ns/$name" '
         "RESTIC_REPOSITORY=\($repository)",
         "RESTIC_PASSWORD=\(env.RESTIC_PASSWORD)",
         "AWS_DEFAULT_REGION=fr-par",
         "AWS_ACCESS_KEY_ID=\(.access_key)",
         "AWS_SECRET_ACCESS_KEY=\(.secret_key)"' |
       kubectl create secret generic "offsite-$name" -n "$ns" --from-env-file=/dev/stdin
   done
   unset RESTIC_PASSWORD key
   ```

4. [Check the restic password](#check-the-restic-password), then
   [that a key cannot destroy anything](#check-that-a-key-cannot-destroy-anything).

## Check the restic password

After the loss of the cluster, the backups are read with the password of Secret Manager. A
restore does not prove that it is the right one, since it uses the password of the cluster.
This compares it with the one of each Secret, and shows neither. It needs `PROJECT` from
the [setup](#set-up-the-bucket):

```sh
PASSWORD="$(scw secret version access-by-path secret-path=/offsite-backups secret-name=restic-password revision=latest_enabled project-id="$PROJECT" region=fr-par -o json | jq -r '.data | @base64d | fromjson | .RESTIC_PASSWORD // empty')"
kubectl get replicationsource -A -o json | jq -r '.items[] | [.metadata.namespace, .spec.restic.repository] | @tsv' | while read -r ns secret; do
  if [ -n "$PASSWORD" ] && [ "$PASSWORD" = "$(kubectl get secret "$secret" -n "$ns" -o jsonpath='{.data.RESTIC_PASSWORD}' < /dev/null | base64 -d)" ]; then
    echo "$ns/$secret: same password"
  else
    echo "$ns/$secret: DIFFERENT"
  fi
done
unset PASSWORD
```

If one is different, its backups cannot be read without the cluster. When they are still
few, start them again: delete the Secret, delete the folder `<namespace>/<name>` of the
bucket in the Scaleway console, and [create the Secret again](#give-the-cluster-its-keys).

## Check that a key cannot destroy anything

This writes a test object with the key of Bookjar, tries to destroy it, then hides it:

```sh
s3() {
  kubectl get secret offsite-bookjar -n bookjar -o json |
    jq -r '.data | map_values(@base64d) | "user = \"\(.AWS_ACCESS_KEY_ID):\(.AWS_SECRET_ACCESS_KEY)\""' |
    curl -sS -o /dev/null -K - --aws-sigv4 aws:amz:fr-par:s3 "$@"
}
URL="https://s3.fr-par.scw.cloud/$BUCKET/bookjar/delete-check"
VERSION="$(s3 -X PUT --data test -D - "$URL" | tr -d '\r' | awk 'tolower($1) == "x-amz-version-id:" {print $2}')"
echo "version: $VERSION"
s3 -X DELETE -w 'destroy: %{http_code}\n' "$URL?versionId=$VERSION"
s3 -X DELETE -w 'hide: %{http_code}\n' "$URL"
s3 -w 'read another namespace: %{http_code}\n' "https://s3.fr-par.scw.cloud/$BUCKET/authentik/delete-check"
```

It must print a version, then `destroy: 403`, `hide: 204` and
`read another namespace: 403`. With `destroy: 204`, whoever steals a key can erase the
backups: do not rely on them until the policy is fixed.

## Unblock a backup

1. Read the end of the last attempt, with `NS` and `NAME` as in
   [Read a backup](#read-a-backup):

   ```sh
   kubectl get replicationsource "$NAME" -n "$NS" -o jsonpath='{.status.latestMoverStatus.logs}'
   ```

   It stays empty until the attempts have failed for a while. The current one is then in:

   ```sh
   kubectl logs "job/volsync-src-$NAME" -n "$NS" --tail=20
   ```

2. When it says `repo already locked`, an earlier attempt was killed and
   left its lock behind. The next attempt removes it after this, once the lock is 30
   minutes old:

   ```sh
   kubectl patch replicationsource "$NAME" -n "$NS" --type merge -p "{\"spec\":{\"restic\":{\"unlock\":\"$(date +%s)\"}}}"
   ```

When the alert is about the dump of a database, look at its job instead, which VolSync
does not wait for:

```sh
kubectl get cronjob,job -n "$NS"
```

## Replace a key

1. Delete the key in the Scaleway console, under **IAM**, **API keys**. Its description
   is the namespace and the name of the backup.
2. Delete its Secret, here the one of Bookjar:

   ```sh
   kubectl delete secret offsite-bookjar -n bookjar
   ```

3. [Give the cluster its keys](#give-the-cluster-its-keys) again.

## Bring deleted backups back

A deleted object is only hidden for 30 days. Showing the objects again is not enough: when
VolSync no longer finds its repository, it creates an empty one in the same place, whose
files replace the old ones. So the old repository is copied to a new folder, as it was
before the deletion.

1. When a key leaked, [replace it](#replace-a-key) first, or the backups can be hidden
   again.
2. Choose the backup, as in [Read a backup](#read-a-backup), and a time in UTC when it was
   still whole:

   ```sh
   NS=bookjar
   NAME=bookjar
   BEFORE="2030-01-31T18:00:00Z"
   ```

3. Copy it, with [rclone](https://rclone.org/) and the key of the owner. `BUCKET` and
   `PROJECT` come from the [setup](#set-up-the-bucket):

   ```sh
   DIR="$(mktemp -d)"
   scw object config get type=rclone name=offsite project-id="$PROJECT" region=fr-par > "$DIR/rclone.conf"
   rclone --config "$DIR/rclone.conf" copy "offsite,version_at='$BEFORE':$BUCKET/$NS/$NAME" "offsite:$BUCKET/$NS/$NAME-recovered"
   rm -r "$DIR"
   ```

4. Send the backups there from now on. [Replacing the key](#replace-a-key) later points
   the Secret at the old folder again, so do this step after it each time:

   ```sh
   kubectl patch secret "offsite-$NAME" -n "$NS" -p "{\"stringData\":{\"RESTIC_REPOSITORY\":\"s3:https://s3.fr-par.scw.cloud/$BUCKET/$NS/$NAME-recovered\"}}"
   ```

5. [Read the backup](#read-a-backup) to check it.
