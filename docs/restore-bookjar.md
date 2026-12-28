# Restoring Bookjar

Every write to the Bookjar database reaches the `bookjar-backups` bucket within
seconds, and stays recoverable for 30 days. How it works is in
[ARCHITECTURE.md](../ARCHITECTURE.md#sqlite-backups).

## Check the backup

This rebuilds the latest state next to the running application, and checks its
integrity:

```sh
kubectl exec -n bookjar deploy/bookjar -c backup -- /usr/local/bin/litestream restore -force -integrity-check full -o /tmp/check.db /var/lib/bookjar/bookjar.db
```

## The volume is lost or corrupt

The application restores the latest state by itself when it starts on an empty
volume. Remove what is left of the old one:

```sh
kubectl delete deployment,pvc bookjar -n bookjar
```

Then sync the `bookjar` Application. While the bucket does not answer, the pod
stays in `Init`: it never starts on an empty library.

## From an exported file

This is the only way back when the bucket is lost too. It takes a full backup
exported from the application's settings, replaces the whole library with it, and
works while the application runs:

```sh
kubectl exec -i -n bookjar deploy/bookjar -c app -- /usr/local/bin/bookjar restore -db /var/lib/bookjar/bookjar.db - < bookjar.db
```

## Going back to a point in time

For a deletion or a bad migration. Everything written after the chosen time
disappears from the application, but stays in the bucket: restoring a later time
brings it back.

1. Restart the application on the state it had at that time, in UTC:

   ```sh
   kubectl patch deployment bookjar -n bookjar --type json -p '[{"op": "replace", "path": "/spec/template/spec/initContainers/0/args", "value": ["restore", "-force", "-timestamp", "2030-01-31T18:00:00Z", "/var/lib/bookjar/bookjar.db"]}]'
   ```

2. Check the library, then sync the `bookjar` Application right away. Until that
   sync, any restart of the pod goes back to the chosen time again.
