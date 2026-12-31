# Backup and recovery

Target **24 hours of data loss at most** and **service restoration within eight hours**. These are objectives until a timed drill proves them. Recovery must keep the single-instance limit. Use the local NixOS VM with synthetic data to qualify changes. Use a private directory on the existing host for production verification.

## Coverage

| Mechanism | Schedule | Scope |
| --- | --- | --- |
| Restic | 02:00 UTC daily, 7 daily, 4 weekly and 6 monthly snapshots | Cold copies of declared stateful apps and ntfy, pinned images and an optional native PostgreSQL dump |
| AWS Backup | 05:00 UTC daily, seven days | Crash-consistent recovery of the instance and attached storage |
| Git and signed releases | Every promotion | Desired configuration, exact closure and image identities |
| Independent escrow | At enrollment and rotation | Restic recovery credential, application key material and recovery access to AWS, KMS and the offline Nebula CA |

Encrypted S3 versioning provides another recovery option for damaged or deleted repository objects. Restic retention does not expire noncurrent S3 versions. Track storage charges and review any lifecycle policy before adding it. The runtime role can prune current Restic objects. Preserve independent recovery access.

The default application snapshot excludes runtime secret files, the GitOps journal, Nix store, Prometheus metrics, logs and optional OpenBao state. The ntfy database and application data can contain sensitive information. Protect all recovered files. Preserve original application keys separately.

## Establish and verify backups

On the production host, initialize **once** after checking the exact new bucket and the mounted volume. For an existing repository begin with `snapshots`. Never initialize over unexplained missing snapshots.

```sh
sudo findmnt /srv/lucidity
sudo lucidity backup init
sudo lucidity backup run
sudo lucidity backup snapshots
sudo lucidity backup check
sudo lucidity backup restore latest /var/lib/lucidity-restore/drill01
```

The backup shares a lock with the deployment service. It stops active writers, copies state into `/srv/lucidity/.backup-stage`, then restarts those services in reverse order before uploading. This causes an outage during the local copy. Allow room on the data disk for a second copy and space on the recovery filesystem for a restore. If necessary mount an encrypted temporary volume at `/var/lib/lucidity-restore` on the same instance before the drill. Never use a symlink. The restore command requires a new child directory and verifies the recovered content. The regular check reads a 5% subset. Run `sudo lucidity backup check-full` during a planned full repository audit.

Inspect `/var/lib/lucidity-restore/drill01/srv/lucidity/.backup-stage/`. Compare `images.json` with the chosen successful release. Check the directories listed in `/etc/lucidity/backup.json`, ownership, sample hashes, Matrix signing identity and the optional `postgres.sql`. Verify the recovery point in AWS Backup independently. Record snapshot IDs, recovery time, integrity results, downtime and follow-up work. Securely retire the drill directory after review.

## Recover application state

1. Choose one recovery point and its compatible release. Stop promotions and place the edge in quarantine if necessary. Preserve SSM access. Stop `lucidity-gitops.timer` and `lucidity-backup.timer`, wait for active jobs to finish, and record the current deployment status. Capture a pre-recovery backup if safe.
2. Restore the chosen snapshot using its ID and a new directory. Inspect it before replacing anything. Stop writers, scheduled jobs and the bridge first. Stop OpenPost, Continuwuity and ntfy. Keep current data isolated for a possible reversal. Preserve the live `.gitops` journal and sequence floor.
3. Recover each application directory to its declared path with original numeric ownership, permissions and extended attributes. Match the container slot and UID. Resolve the service-managed ntfy state path before copying. Restore a native PostgreSQL dump into a prepared compatible cluster under DBA supervision. OpenPost's embedded database is inside its cold copy.
4. Restore the matching secret versions through the approved process. Preserve OpenPost's encryption key, Matrix signing keys and database, OOYE registration and bridge database together. Confirm the restored jobs cannot publish twice. Start only compatible code. Use [maintenance rollback](gitops.md) when the matching closure differs from the current one.
5. Check `/etc/lucidity/health`, SSM, mesh, a saved draft and its media, the scheduled queue, Matrix identity, federation and any enabled bridge. Verify alert delivery and run a new backup. Reconcile the signed channel before restarting the timers and reopening the edge.

## Recover a disk or host

Quarantine traffic first. Confirm the exact device IDs, snapshots, KMS grants, availability zone and retained data. A missing data mount blocks normal operation. Recover it before starting workloads. Never format a volume that may contain state. The fixed bootstrap document refuses unexpected filesystems.

Prefer repairing the existing instance. For a lost volume, restore to a new encrypted disk while preserving the original, then review the infrastructure mapping, bootstrap coordinates and device identity together. A replacement host requires separately authorized retirement of the previous instance before creation. Normal plans deliberately reject replacement. Reuse the EIP only after confirming the recovered system is authoritative. Use the reviewed vendor AMI, restore persistent data and release history, compare the sequence floor against the latest verified channel, and approve a new sequence for any required rollback. Do not replay an old channel or reset the journal to bypass verification. Check reboot persistence and complete the application recovery checks before restoring DNS.
