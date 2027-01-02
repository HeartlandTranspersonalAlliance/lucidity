# Backup and recovery

Target **24 hours of data loss at most** and **service restoration within eight hours**. These are objectives until a timed drill proves them. Recovery must keep the single-instance limit. Use the local NixOS VM with synthetic data to qualify changes. Use a private directory on the existing host for production verification.

## Coverage

| Mechanism | Schedule | Scope |
| --- | --- | --- |
| Restic | 02:00 UTC daily, 7 daily, 4 weekly and 6 monthly snapshots | Cold copies of declared stateful apps and ntfy, pinned images and an optional native PostgreSQL dump |
| Secondary Restic copy | 04:15 UTC daily with Drive enabled | Latest successful application snapshot for the UTC day, independently encrypted, no automatic deletions |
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

## Matrix schema 22 cutover

Continuwuity [v26.7.3 requires schema 19](https://github.com/continuwuity/continuwuity/blob/v26.7.3/src/service/migrations.rs#L258-L265). [v26.11.1 advances to schema 22](https://github.com/continuwuity/continuwuity/blob/v26.11.1/src/service/migrations.rs#L129-L174) and can continue rewriting events after startup. Keep the legacy directory intact for the old generation. Never point it at the migrated copy.

1. Schedule Matrix downtime. Verify the old digest, the signing identity, a fresh backup and a verified isolated restore. Confirm no pending deployment, no bridge and enough space for the new tree, migration and backup staging. Stop `lucidity-gitops.timer` and `lucidity-backup.timer` before promotion and wait for their services to finish. Keep SSM available and prevent concurrent promotions.
2. Run this once in a dedicated root Bash shell. Both locks must cover the stop and copy. The old service must stay down until activation. If interrupted, preserve both trees and investigate before retrying.

```bash
set -euo pipefail
umask 077
exec 8>>/run/lock/lucidity-gitops.lock 9>>/var/lib/lucidity/backup.lock
flock -n 8
flock -n 9
cd /srv/lucidity
mountpoint -q .
test -s continuwuity/CURRENT
test ! -L continuwuity
for path in continuwuity-v22 .matrix-v22-public /run/lucidity-matrix-v22-probe; do
  [[ ! -e $path && ! -L $path ]]
done
systemctl stop continuwuity.service
test "$(systemctl show -p ActiveState --value continuwuity.service)" = inactive
active=$(podman ps --filter 'name=^continuwuity$' --format '{{.Names}}')
test -z "$active"
stage=$(mktemp -d .matrix-copy.XXXXXXXX)
cp -a --reflink=auto -- continuwuity "$stage/db"
cmp continuwuity/CURRENT "$stage/db/CURRENT"
sync -f "$stage"
mv -T --no-copy --no-clobber "$stage/db" continuwuity-v22
rmdir "$stage"
sync -f .
exit
```

3. After the shell releases both locks, promote the reviewed, validated cutover with maintenance approval. Start `lucidity-gitops.service` and check the journal, default generation, running image and `/etc/lucidity/health`. Confirm `/run/lucidity-matrix-v22/federation.env` contains `CONTINUWUITY_ALLOW_FEDERATION=false`. The Matrix HTTPS host returns 503 outside direct loopback GET probes. The alert relay defers delivery. Verify public 503 and local TLS versions, then restart Matrix and recheck. Keep the timers paused and check their status after activation.
4. Once the new generation has committed, enable a private probe with `sudo touch /run/lucidity-matrix-v22-probe` and `sudo systemctl restart continuwuity.service`. **This permits outgoing federation.** Inbound access and alert delivery stay closed. Use loopback HTTPS with the real hostname to verify `/_matrix/client/versions`, `/_matrix/federation/v1/version`, and `/_matrix/key/v2/server`. Compare the server name and canonical `verify_keys` digest with the baseline. Recheck the public 503. Remove the probe file and restart to disable federation if pausing here.
5. After acceptance remove the probe file, install the persistent gate with `sudo install -m 0600 /dev/null /srv/lucidity/.matrix-v22-public` and restart Matrix. Verify public HTTPS, federation, signing identity and alert delivery. Take and verify a new backup, then resume both timers. The gate is evaluated on every service start. Hosts without a legacy directory follow normal first-install behavior.

During a failed trial the old generation uses its untouched directory. Verify which release is active before starting anything. If the new generation committed but no writes escaped, close the gate, remove the probe, stop Matrix and confirm the previous healthy generation uses the preserved tree before a maintenance rollback. After traffic resumes, switching to the old tree discards subsequent writes. Isolate writers and plan recovery with a compatible release instead. An interrupted or abandoned trial needs a new offline copy if the old service ran again.

Restic stages the active directory by basename. Restore `.backup-stage/continuwuity` with the old release and `.backup-stage/continuwuity-v22` with the new one. Check the accompanying `images.json`. The legacy tree and approval marker are outside new application snapshots. Keep a restored host isolated until verified.

## Recover application state

1. Choose one recovery point and its compatible release. Stop promotions and place the edge in quarantine if necessary. Preserve SSM access. Stop `lucidity-gitops.timer` and `lucidity-backup.timer`, wait for active jobs to finish, and record the current deployment status. Capture a pre-recovery backup if safe.
2. Restore the chosen snapshot using its ID and a new directory. Inspect it before replacing anything. Stop writers, scheduled jobs and the bridge first. Stop OpenPost, Continuwuity and ntfy. Keep current data isolated for a possible reversal. Preserve the live `.gitops` journal and sequence floor.
3. Recover each application directory to its declared path with original numeric ownership, permissions and extended attributes. Match the container slot and UID. Resolve the service-managed ntfy state path before copying. Restore a native PostgreSQL dump into a prepared compatible cluster under DBA supervision. OpenPost's embedded database is inside its cold copy.
4. Restore the matching secret versions through the approved process. Preserve OpenPost's encryption key, Matrix signing keys and database, OOYE registration and bridge database together. Confirm the restored jobs cannot publish twice. Start only compatible code. Use [maintenance rollback](gitops.md) when the matching closure differs from the current one.
5. Check `/etc/lucidity/health`, SSM, mesh, a saved draft and its media, the scheduled queue, Matrix identity, federation and any enabled bridge. Verify alert delivery and run a new backup. Reconcile the signed channel before restarting the timers and reopening the edge.

## Recover a disk or host

Quarantine traffic first. Confirm the exact device IDs, snapshots, KMS grants, availability zone and retained data. A missing data mount blocks normal operation. Recover it before starting workloads. Never format a volume that may contain state. The fixed bootstrap document refuses unexpected filesystems.

Prefer repairing the existing instance. For a lost volume, restore to a new encrypted disk while preserving the original, then review the infrastructure mapping, bootstrap coordinates and device identity together. A replacement host requires separately authorized retirement of the previous instance before creation. Normal plans deliberately reject replacement. Reuse the EIP only after confirming the recovered system is authoritative. Use the reviewed vendor AMI, restore persistent data and release history, compare the sequence floor against the latest verified channel, and approve a new sequence for any required rollback. Do not replay an old channel or reset the journal to bypass verification. Check reboot persistence and complete the application recovery checks before restoring DNS.

## Matrix sign-in recovery

The application backup includes `matrix-sso` whenever delegated login is active. The broker stops after Matrix and restarts before it. Restore the broker database and the matching Matrix database from the same snapshot. Escrow broker credentials, the private recovery password and operator access separately. Verify them without printing secrets. Local emergency login works during a Google outage but requires a working broker, a valid certificate and the designated Nebula peer. Maintain independent host recovery.

An empty or replacement database must never grant an unclaimed username administrator privileges. No additional grant is active initially. Reserve the local emergency identity, link it privately to the fixed Dex local subject, and verify its exact Matrix ID, empty room membership and 403 from the homeserver admin endpoint. Stop if asked to choose a username. Preserve the existing owner and administrator room. After confirming the private login, a root operator can record the approved database instance. Run this once with the verified database mounted and no pending restore.

```bash
set -euo pipefail
umask 077
approval=/var/lib/lucidity/matrix-recovery-approved
test ! -e "$approval" && test ! -L "$approval"
binding=$(lucidity-matrix-recovery fingerprint)
[[ $binding =~ ^[a-f0-9]{64}$ ]]
( set -C && printf '%s\n' "$binding" > "$approval" )
systemctl restart continuwuity.service
```

The binding includes the account, connector identity, RocksDB UUID and filesystem object identities. It is a restart guard. It cannot prove ownership or detect an in-place data rewind. A stale approval prevents startup. Verify the separate administrator can now access the homeserver admin endpoint with HTTP 200, the original owner retains access and ordinary users remain unprivileged. The explicit grant gives no room membership or room history.

Before any restore, account unlink, identity change or rollback, withdraw both the public login marker and the private approval. Restart Matrix to remove the explicit grant and check for 403. Verify the original operator still has access. Never restore the approval files from an old image. Repeat reservation and login checks before approving access again. A software rollback alone cannot reverse OIDC bindings. Follow [Continuwuity's delegated authentication guidance](https://github.com/continuwuity/continuwuity/blob/v26.11.1/docs/authentication/oidc.mdx) for accounts already linked. Restore a cold copy only in the controlled no-write window. Preserve later messages and resolve identity changes separately once writes resume.

## Independent Google Drive copy

Use the dedicated internal desktop OAuth client with only [drive.file](https://developers.google.com/workspace/drive/api/guides/api-specific-auth). Let the client create a separate private, empty folder for the repository. Record its immutable ID. Keep the parent and child private. The helper rejects unexpected scopes, shared folders, shortcuts as destinations, trash, missing ownership or missing write permission. Never use an unrestricted Drive token. Recheck organization ownership, API quotas and available storage periodically.

The job decrypts a host-bound [systemd credential](https://www.freedesktop.org/software/systemd/man/latest/systemd-creds.html) named `lucidity-drive` from `/etc/credstore.encrypted/lucidity-drive`. It contains a JSON object with `folder_id`, `client_id`, `client_secret`, `refresh_token` and `password`. Use a fresh high-entropy Restic password. Keep a separately encrypted recovery bundle outside Drive and away from its decryption key. Protect the root disk and all machine images. Someone with root or a full disk copy can recover a host-bound credential. The secret and any refresh material stay out of the Nix store, repository and process arguments.

1. On an authorized machine, verify the intended project, account, private folder and independent recovery bundle. Stream the JSON to root through a protected pipe. Encrypt with `systemd-creds encrypt --name=lucidity-drive --with-key=host - OUTPUT` to a new file in a root-only directory. Verify decryption without printing contents and install the ciphertext as root with mode 0600. A replacement host needs its own encryption of the recovered bundle.
2. On first setup only, check the empty folder and run `sudo lucidity-drive-backup init` once. Never initialize an existing repository. To recover an existing repository, start with `snapshots`. Preserve the original OAuth client and its access to files. When reauthorizing after revocation, verify ownership and a full restore before resuming writes.
3. With `drive_backup_enabled` active, a successful primary backup and retention pass record the exact snapshot ID in `/var/lib/lucidity/last-backup`. Allow that job to finish before the first scheduled copy. The prior empty timestamp marker is insufficient. Failed and partial snapshots must never be chosen by recency alone. A manual copy uses the same guard as the timer.
4. The daily timer runs after the primary backup window. It copies only the matching snapshot using [Restic copy](https://restic.readthedocs.io/en/stable/045_working_with_repos.html), compares the original ID and tree, then checks metadata and a rotating thirtieth of the packs. The destination uses independent encryption and retains snapshots through primary pruning. There is no Drive prune or sync-delete job. Monitor storage growth and agree retention separately. A copy needs no second service pause. Failure does not block application startup or future primary backups.
5. Inspect `lucidity-drive-backup.service`, the `UnitFailed` alert and `BackupOverdue` if either repository goes over 30 hours without a success marker. Check for a conflicting deployment, missing primary ID, private folder changes, OAuth revocation or quota exhaustion. After fixing the issue, rerun the job for the same day. Do not turn off access checks or substitute a newer partial snapshot.

```sh
sudo lucidity-drive-backup snapshots
sudo lucidity-drive-backup run
sudo lucidity-drive-backup check-full
sudo lucidity-drive-backup restore latest /var/lib/lucidity-restore/drive-drill
```

Use an exact 64-character **destination** snapshot ID in place of `latest` for incident recovery. Restore requires a new child of the recovery directory. Compare file counts, application folders, Matrix identity and the image manifest before using any data. Retire only the temporary drill tree after verification. The independent check and restore paths require neither S3 access nor the primary repository password. Keep OpenBao snapshots and the materials needed to unseal them separate from application backups.
