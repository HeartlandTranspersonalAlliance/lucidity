# Launch and operations

## Qualify a release locally

Use a clean checkout of the reviewed commit on a Linux workstation with KVM, enough disk for the Nix closure and virtual disk, and network access to the public image registries. Keep production data, AWS credentials and provider accounts out of the VM. There is exactly one EC2 instance in this design. Neither qualification nor a restore drill should create another one.

```sh
nix develop
lucidity check
lucidity infra check
bash scripts/soak.sh smoke
lucidity vm load
# For capacity or service changes
lucidity vm soak
```

The hermetic `lucidity vm test` boots a NixOS guest, checks private file permissions, exercises the backup contract, blocks unsafe restore destinations and checks persistence after reboot. Its external images are disabled. The networked smoke and full qualification guests pull the pinned images on separate empty test disks and exercise the deployed Nginx routing. The 90-second smoke test runs on pull requests, in the merge queue and on main. Guest readiness failures and recent container diagnostics appear in the validation log.

### Advisory launch test

Run `lucidity vm load` on a KVM host. Alternatively, run the same local QEMU guest on a GitHub runner with `gh workflow run validate.yml --ref main -f vm_load=true`. The manual run has its own concurrency group, no production environment, read-only repository access and no release publication. The required checks on pushes, pull requests and merge groups stay in place. The load run cannot be promoted.

After the initial backup and restart, the guest sends simultaneous HTTPS requests to each of three loopback routes with the guest CA and the real test hostnames. It runs 100 seconds each at 1, 4 and 8 clients **per site** with at most one burst per second. It checks each response body, records errors, successful-request p50/p95/p99 end-to-end latencies including TLS, available memory, swap and disk use in `report/load.json`, checks for OOM events and verifies the restore. Inspect the `vm-load` artifact or the local report. A partial report without `passed` indicates an incomplete or unsuccessful run. The synthetic disk is 16 GiB. These read-only probes do not predict media processing or federation throughput.

The initial two-workload profile can launch with `LUCIDITY_QUALIFIED_REVISION` unset. It uses a single `t3a.medium`, 40 GiB root and 60 GiB data disks, OpenPost and Continuwuity, with OOYE, extended monitoring and OpenBao disabled. Production signing and infrastructure apply still require independent approval. The 90-second smoke test remains required. A five-minute run or a smoke pass never creates a 72-hour attestation.

### Qualifying changes in capacity or services

The full 72-hour run uses two vCPUs and 4096 MiB. Every cycle exercises four concurrent clients against each of OpenPost readiness, Matrix versions and the static site. The guest requires healthy services, available memory above 15%, filesystem use below 80%, no kernel OOM events, daily backup and check, and verified restoration of a known file. It shuts down on success or failure. Keep `.lucidity/qualification-*/report/` with the commit, health timestamps and final pass marker. A missing marker fails the test. The VM disk is outside the shared report.

Review the evidence with a second operator. Rehearse representative publishing, queued media, Matrix traffic, restore and rollout failure using disposable data. Measure peak memory, response times, swap, disk headroom, backup downtime and projected storage growth. A local VM cannot reproduce T3 CPU credit depletion, EBS latency or vendor API availability. Check EC2 credit balance and actual performance before opening traffic. If headroom is inadequate, investigate and repeat locally at the proposed size before approving a resize. Change the VM profile and its checks with any host size change.

For changes to this profile, run `lucidity vm soak`. After acceptance, set protected GitHub **production** environment variable `LUCIDITY_QUALIFIED_REVISION` to the full Git commit ID in that report. This is an operator attestation. GitHub verifies ancestry and compares the instance type, disk sizes, workload keys and optional services before signing or applying compute or edge. An inventory change within that profile still needs smoke tests and review. Use the same value for approved local infrastructure applies. A rollback older than the attestation needs review of the earlier qualification evidence. Never use the smoke test as qualification.

### Single-commit OOYE exception

An independent reviewer may approve skipping the 72-hour run for one exact commit that enables only OOYE on the initial, unqualified host profile. The candidate must use a `t3a.medium`, 40 GiB root and 60 GiB data disks, exactly the OpenPost and Continuwuity workload keys, an empty `ecr_apps` object, and no extended monitoring or OpenBao. Normal firmware checks, validation, smoke tests, maintenance approval when required and production review still apply.

1. Review the candidate and record the reason for accepting the untested load. Use the full 40-character commit ID from the successful validation push to `main`.
2. Leave `LUCIDITY_QUALIFIED_REVISION` unset and set `LUCIDITY_OOYE_WAIVER_REVISION` in the protected GitHub **production** environment to that exact ID. Promotion checks the candidate commit. Compute and edge applies check the workflow checkout commit. For an approved local apply, pass the same variable only to that invocation.
3. Verify that the job log reports `72-hour soak SKIPPED` for the reviewed commit. Remove the waiver after the approved operations and before any rollback. It establishes no qualification baseline. It cannot cover a descendant, even one with identical capacity. Complete and review the full run before setting `LUCIDITY_QUALIFIED_REVISION`.

## Prepare production

Follow [the foundation steps](../tofu/README.md) and [release trust setup](gitops.md). Confirm the actual regional AMI and record its firmware mode before building the first production candidate. Require independent approval and restricted main-branch access to the GitHub production environment. Check the GitHub OIDC subject, permissions and cache signatures. Keep both deployment and backup buckets private.

Provision the empty secret containers in AWS Secrets Manager using the approved private operator process. Use JSON under `lucidity/production/`. No values belong in Git, Terraform, the Nix store, tickets, CI, bootstrap payloads or diagnostic output. Use the references and runtime wrapper specified in [AGENTS.md](../AGENTS.md). The resolver uses the instance role, a local AWS Workload Credentials Provider and `asm-exec`. Production and test references cannot cross environments.

| Secret | JSON fields | Provisioning notes |
| --- | --- | --- |
| `admin` | `ssh_public_key` | Authorized operator public key in OpenSSH format |
| `nebula` | `ca`, `cert`, `key` | Public CA certificate and the host's own PEM certificate and private key |
| `monitoring` | `ntfy_alertmanager_token` | Independent token created by `ntfy token generate` on a trusted system |
| `restic` | `password` | High-entropy repository password escrowed independently of the host |
| `cloudflare` | `dns_api_token` | Scoped DNS-01 credential for this zone |
| `openpost` | `jwt_secret`, `encryption_key` | Independent, stable keys for the fresh installation |
| `matrix` | `registration_token` | Only for temporary private registration |
| `matrix` | `alerts_access_token`, `alerts_room_id` | Required before enabling production Matrix alerts |
| `ooye` | `registration`, `policy` | Stage both before appservice registration and the first enabled release |

The resolver creates private files in `/run/lucidity/secrets`. Services receive systemd credentials or individual read-only mounts. The publisher token provisions a write-only ntfy user for `lucidity-alerts`. Use [application enrollment](applications.md) for the detailed field contracts.

For rotation schedule a maintenance window. Preserve a recoverable previous version, stop writers and refresh the provider cache. Rebooting after a successful backup and approved rotation refreshes the provider, runtime files, mounted credentials and services together. Check SSM access first and run all health and authentication probes afterward. For application encryption keys and the Restic password follow their native rekey procedures before changing the stored value.

## Private administration

Create the Nebula CA offline. Use a private working directory outside the checkout and restrict filesystem permissions. Keep CA signing material offline and enroll each operator separately. Example addressing for a clean mesh follows.

```sh
umask 077
nebula-cert ca -name "Lucidity"
nebula-cert sign -name lucidity -ip 100.96.0.1/16 -groups server,lighthouse,relay
nebula-cert sign -name operator01 -ip 100.96.0.10/16 -groups admin
```

Protect the CA key with offline storage. Install only the CA certificate and the matching host pair in the Nebula secret. Configure each client with its own keypair, the public CA certificate, lighthouse host `100.96.0.1` and a static host map from `100.96.0.1` to `mesh.heartlandta.org:4242`. Set client outbound rules for TCP 22 and 443. The server permits only the `admin` certificate group to reach these ports over Nebula. `admin` has passwordless sudo. Verify the SSH host fingerprint over SSM before first use.

The compute stage has no inbound rules. Use the [SSM tunnel](../tofu/README.md#private-bootstrap-and-cutover) and loopback probes during private enrollment. The edge stage opens UDP 4242 and Cloudflare-only TCP 443. Verify `ssh admin@100.96.0.1` over the mesh after edge. Keep SSM available for recovery. Block lost device fingerprints in `revoked_certificates` and promote the change. Replace compromised SSH authorizations too. Rotate host and CA credentials before expiry.

## Matrix delegation on the existing site

The `hta-site` repository publishes these files on GitHub Pages. The existing site stays at `heartlandta.org`. The following resources must return HTTP 200 directly.

| URL | JSON |
| --- | --- |
| `https://heartlandta.org/.well-known/matrix/client` | `{"m.homeserver":{"base_url":"https://matrix.heartlandta.org"}}` |
| `https://heartlandta.org/.well-known/matrix/server` | `{"m.server":"matrix.heartlandta.org:443"}` |

Use `lucidity matrix check` and the [Cloudflare procedure](guides/matrix-discovery.md) to check JSON headers, CORS and rollback. A DNS-only apex bypasses Cloudflare rules. GitHub Pages ignores `_headers`. Check client discovery and federation with a remote homeserver before issuing real `@user:heartlandta.org` identities.

## Read-only dashboard

Open [Lucidity](https://dashboard.heartlandta.org/) with the Lucidity Google provider and a verified `@psychedelickc.org` address. The dedicated Access application covers the entire hostname. Require Google in addition to the email domain. Keep its audience separate from OpenPost. Nginx checks the dashboard assertion even on loopback and Nebula. Keep Cloudflare caching off for these private responses and redirect HTTP to HTTPS for this hostname.

Use the time selector for one, six or 24 hours of history. Select a service to see what it checks. The overview reports observed availability at two-minute intervals and excludes missing samples from the denominator. The response card averages successful public probes at each sample. A process check alone does not confirm sign-in, publishing or message delivery.

Alert history groups by rule and samples every minute. It shows current pending and firing rules and up to 100 recent incidents. First observed times are limited by the 24-hour window. Priority is assigned by the dashboard. Heartbeat indicates rule evaluation, so continue to check the private Matrix Alerts room for delivery. Backup capacity uses the existing staging estimate and shows an unavailable reading after three hours.

The unprivileged `lucidity-dashboard.timer` refreshes an atomic snapshot under `/run/lucidity-dashboard` once per minute with fixed localhost queries. A failed collection leaves the last complete file in place. A refresh error or a clock difference over four minutes triggers a warning. Inspect `lucidity-dashboard.service`, `lucidity-dashboard-access.socket` and `lucidity-dashboard-access.service` over the mesh. Check the shared certificate SAN and expect a direct unauthenticated HTTPS GET of `/snapshot.json` at the origin to return 403. The public path should require Google login. Do not enable a public probe that mistakes the login page for dashboard health.

## Routine checks and alerts

```sh
sudo lucidity status
sudo lucidity apps list
sudo /etc/lucidity/health
sudo lucidity logs openpost
sudo journalctl -u lucidity-gitops -u lucidity-backup --since today
sudo systemctl list-timers 'lucidity-*'
```

Use mesh SSH port forwarding for loopback Prometheus on 9090 and Alertmanager on 9093. Journald retains up to seven days or 1 GiB and Prometheus retains up to fifteen days or 2 GB. Confirm node, HTTPS and systemd probes. Review actual memory, CPU credits, TLS expiry, backup age, failed units and deployment drift. Inspect storage use before large image or OS updates. See [generation cleanup](gitops.md) and [recovery](recovery.md).

Create an ntfy reader using the interactive `ntfy user add` command with the service database as `ntfy-sh`. Grant it `ntfy access USER lucidity-alerts ro` and subscribe over HTTPS. Keep anonymous access denied. Test that an unauthenticated publish fails, a controlled firing and recovery reach the reader, and the daily heartbeat arrives. For CI, use a separate user with write-only access to `lucidity-ci`, a distinct `NTFY_CI_TOKEN` GitHub secret and a read-only subscription. An external monitor or a person must detect missed heartbeats when this host is down.

`extended_monitoring` enables Grafana, Loki and Alloy. First provision stable `grafana_secret_key` and `grafana_admin_password` fields in the monitoring secret. `openbao` enables [an isolated local Raft service](../operator/README.md) and requires its own initialization, unsealing, access policy and recovery drill. Keep these options disabled until resource use and persistence have been qualified. AWS Secrets Manager remains the runtime source for this deployment.

### Backup staging capacity

Production runs `lucidity-backup-capacity.timer` every 15 minutes. The check
subtracts an estimated full local copy of the active sources in
`/etc/lucidity/backup.json` and the image manifest from available bytes on
`/srv/lucidity`. Matrix media is already part of the Matrix source. The check
uses allocated blocks and counts hard links once per copied tree. It measures
current usage without forecasting new writes, metadata overhead or reflink
savings. An additional native PostgreSQL dump would need its own estimator.

**BackupStagingLowDisk** fires when projected free bytes divided by total
filesystem bytes falls strictly below 20%. At or above 20% the warning clears.
With Matrix enabled, only the private Alerts room receives this warning and its
recovery. The usual four-hour reminder interval applies while it is active.
The existing **LowDisk** alert still covers actual free space on both disks.

On a warning, check the latest readings and growth of each backup source.
Revisit Cloudflare R2 if Matrix media is driving the shortfall. A warning
never changes storage or skips a backup. The [recovery guide](recovery.md)
describes staging space and restore requirements.

```sh
systemctl list-timers lucidity-backup-capacity.timer
sudo cat /var/lib/lucidity-metrics/backup-capacity.prom
```

The collector checks the outer deployment and backup lock before scanning
and again when measuring free space. A busy lock or failed scan preserves
the last complete sample. **BackupProjectionUnavailable** warns if the
reading is absent or over three hours old for 20 minutes. Check the mount,
backup status and `journalctl -u lucidity-backup-capacity`. Once the backup
finishes, use `sudo systemctl start lucidity-backup-capacity` to resample.
This check reads filesystem metadata and leaves running services alone.

### Private Matrix alerts

**Dale checks the Alerts room daily.** Expect a heartbeat roughly every 24 hours. If it is overdue beyond a few minutes of grouping delay, resolves, or the room is unavailable, check ntfy and investigate the host and notification services through the private administration path. A heartbeat confirms delivery only. Both channels run on Lucidity, so a host outage can silence both. This daily check is the independent safeguard.

For a fresh host, set `matrix_alerts_enabled` to false in the production inventory until enrollment is complete. Use a private, non-federated, invite-only, unencrypted **Alerts** room with only `@dale:heartlandta.org` and the non-admin sender `@lucidity-alerts:heartlandta.org` joined. Give the sender permission to post ordinary messages only. Keep registration closed. The relay checks the identity, membership and room settings before each notice. It sends only fixed text for known alerts and statuses. Inspect details privately in Alertmanager.

Before promoting `matrix_alerts_enabled = true`, provision the sender's dedicated device token and the room ID in the two fields above. Missing fields can block the shared credentials service at boot. Preserve other required fields. Alertmanager authenticates to the relay with a separate, ephemeral local key. Only the relay receives the Matrix credentials. It connects directly to Continuwuity on loopback. The ntfy webhook remains in the same receiver.

After an approved deployment or rotation, check the units and send a synthetic alert from the host. This reaches both channels. Allow several minutes for grouping, expiry and recovery.

```sh
systemctl is-active lucidity-matrix-alerts alertmanager alertmanager-ntfy
end=$(date -u -d '+2 minutes' +%FT%TZ)
curl --fail --silent --show-error --noproxy '*' -H 'Content-Type: application/json' \
  --data "[{\"labels\":{\"alertname\":\"TestAlert\"},\"endsAt\":\"$end\"}]" \
  http://127.0.0.1:9093/api/v2/alerts
```

Confirm firing and resolved `TestAlert` notices in both channels and the next scheduled heartbeat. For failures check `journalctl -u lucidity-matrix-alerts`, the sender's session and the room settings privately. Keep tokens and room identifiers out of logs and tickets. To rotate credentials, issue a replacement sender session, update only `alerts_access_token` through the approved secret process, refresh runtime credentials during maintenance as described above, repeat the test, then revoke the previous session. Revoke a compromised session immediately.

## Matrix Workspace sign-in

Use an OAuth-capable Matrix client. Choose `heartlandta.org` as the homeserver, continue to the browser and select **Sign in with Google**. Check that the homeserver is `matrix.heartlandta.org`. Google authenticates the Workspace user. The internal OAuth audience and Dex's verified hosted-domain check must both stay enabled for `psychedelickc.org`, `heartlandta.org` and `safejourneysanctum.org`. The requested identity scopes are OpenID, profile and email. There is no Directory reader, group sync, automatic admin role or automatic room membership.

* Prelinked users go to their existing Matrix username. Stop if prompted to choose a different name.
* New Workspace users choose an available username. An existing account owner selects the original name and confirms the old Matrix password **once on the homeserver**. Never send a password to an operator. Confirm the exact Matrix ID on a repeat login and keep any working session open until device recovery is verified.
* Existing Matrix sessions can outlive a Google sign-out or suspension. Review account access and terminate Matrix sessions separately when someone leaves. Password-only clients cannot open new sessions with delegated authentication enabled.

### First activation

1. Run the [isolated rehearsal](../tests/matrix-sso/README.md). Verify the existing internal Google client callback `https://matrix.heartlandta.org/_auth/callback`. Preserve the issuer, the connector IDs and the separate local recovery identity. Check the exact [metadata import](../tofu/README.md) and runtime access. The four nonempty fields in `lucidity/production/matrix-sso` are `google_client_id`, `google_client_secret`, `matrix_client_secret` and `recovery_bcrypt`. Keep the new password in separate encrypted custody. No secrets belong in the Nix configuration, plans or command arguments.
2. Check a fresh backup and verified restore. Confirm independent host access during a shared credential refresh. Check that the two approval files described below are absent. Stage the reviewed system with Google sign-in gated. The existing Matrix federation gate is independent. Dex listens on loopback. A dedicated TLS route on the Matrix container gateway accepts only discovery, keys and code exchange. Full recovery requires the private operator peer.
3. For each explicitly approved prelink, verify the immutable Google user ID, active primary account and intended localpart privately. Check for active and retired name collisions and existing bindings. Never infer a binding from a matching email prefix. Use the pinned issuer and exact Dex subject encoding verified by the rehearsal. Rehearse the whole batch on an isolated cold copy. Stop writers and the homeserver before a single-use offline enrollment. Disable federation and public listeners. Keep maintenance commands, generated passwords and replies in memory with logging disabled. Discard random local passwords for new Google-only users. Never send administrative commands to a room. A failed batch can be partial. Keep the gate closed, investigate and recover from the pre-write copy before retrying.
4. Prove the separate [private recovery path](recovery.md#matrix-sign-in-recovery) before opening public sign-in. Check a non-admin account, the original owner, `lucidity-app-health`, federation, OOYE, Alerts, existing sessions and closed public registration. Verify the public client discovery document on the apex and direct TLS issuer access from the actual container. Public access to the private connector must return 404 once the gate opens.
5. Only after acceptance, create the empty root-owned marker `/srv/lucidity/.matrix-sso-public` with mode 0600. Without it Nginx holds public browser sign-in at 503. Check the real Google redirect, existing-account challenge and repeat login with the account holder. Each prelink still needs its holder's first real login for end-to-end verification. Do not collect session tokens or send invitations.

The issuer and homeserver use the same HTTPS name. Keep the authentication endpoints out of caches and access logs. Inspect service state, private discovery and health probes without printing query strings, tokens or user details. Removing the public marker pauses new browser authentication. It does not revoke sessions or stop federation.
