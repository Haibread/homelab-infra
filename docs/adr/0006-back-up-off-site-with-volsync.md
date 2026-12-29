# 0006. Back up off-site with VolSync

- **Status**: accepted
- **Date**: 2026-12-29

## Context

The backups of the databases go to the object store of the Ceph cluster that also
holds the databases, and the volumes of the applications have no backup. The loss
of Ceph or of the site loses the data and its backups together.

CloudNativePG archives a database to one destination, and Litestream replicates to
one. Neither encrypts what it sends. A database that cannot archive its WAL keeps
it on its own volume, so a remote destination that stops answering ends up
stopping the database.

## Decision

Every night, VolSync sends the volumes to a bucket at Scaleway, in Paris, with
restic. PostgreSQL databases are first dumped to a volume of their own. The backups
in Ceph stay, and remain the first choice for a restore.

The key of the cluster can hide an object of the bucket, not destroy it.

## Consequences

- The data survives the loss of Ceph and of the site.
- Everything is encrypted before it leaves, and one tool restores all of it.
- An outage of the Internet or of Scaleway has no effect on the applications.
- After the loss of Ceph, up to a day of changes is lost.
- Without the restic password, the backups cannot be read. It has to be kept
  outside the cluster.
- One more operator to update, which can read and write every Secret of the cluster,
  and an external service to pay for.
- The Secrets created by hand are still not backed up.

## Alternatives considered

- **Sending the backups of CloudNativePG and Litestream straight to the external
  bucket.** No new component, but no encryption on our side, and an outage of two
  days could fill the volume of a database.
- **Copying the buckets of Ceph with rclone.** It keeps the point-in-time recovery,
  but copies damage along with the data, and the volumes need another tool anyway.
- **Velero.** It also saves the Kubernetes objects, which this repository already
  holds. It needs volume snapshots, or reads the volumes while they change.
- **OVHcloud Object Storage.** Cheaper, but its documentation lists no separate
  permission to destroy a version. Object Lock counts from the upload, and restic
  uploads a block once: the oldest ones would lose their protection. The same
  provider also holds the DNS zone of `basget.io`.
