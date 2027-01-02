# Matrix sign-in and board provisioning rehearsal

This change is for review. It adds an isolated test, a read-only Directory client, account and role planning, and a timer definition. No Lucidity deployment imports the timer or changes the active authentication mode. No live Workspace or homeserver access is required to run these checks.

## What a member sees

Choose the homeserver `heartlandta.org` in an OAuth-capable Matrix client. The browser continues to the sign-in service. **Sign in with Google** is the primary action. The secondary emergency option requires private operator access and separate credentials. It does not use a Google password.

The internal Google client and [Dex hosted domain check](https://dexidp.io/docs/connectors/google/) must both restrict sign-in. The allowed Workspace domains are `psychedelickc.org`, `heartlandta.org` and `safejourneysanctum.org`. Other Workspace users get ordinary accounts. Room and space permissions are independent of homeserver administration.

[Continuwuity 26.11.1](https://github.com/continuwuity/continuwuity/blob/v26.11.1/docs/authentication/oidc.mdx) enforces OAuth-only login when delegated authentication is enabled. Clients requiring the legacy Matrix password flow cannot start new sessions. For an existing Matrix account, select the existing username and confirm the old password once on the homeserver. Keep `prompt_for_localpart` enabled. Never auto-claim an occupied name. Keep an independent operator recovery path if the broker fails.

## Scheduled and manual provisioning

The [schedule](schedule.nix) defines one foreground service for both paths. It requires an explicit reviewed runner. After activation, the timer checks every 15 minutes UTC and catches up after downtime. To request an immediate run on the host, use `sudo systemctl start lucidity-matrix-board.service`. Inspect the result with `systemctl show lucidity-matrix-board.service -p Result -p ExecMainStatus`. Concurrent start requests share the same service. No service is installed by the rehearsal.

1. Pin the immutable ID of `board@psychedelickc.org` in the approved Workspace. [Read](../../scripts/matrix_directory.py) its direct membership over HTTPS using a short-lived token with only `admin.directory.group.member.readonly`. Process every page. Reject stale, duplicate, partial or malformed data. A failed read must never become an empty roster. Limit access to active direct internal people. Nested groups and external addresses do not qualify.
2. [Plan accounts](../../scripts/matrix_board.py) using a complete local identity snapshot including deactivated, reserved and application-service accounts. The email username selects the initial lowercase Matrix name. For example, the synthetic address `sample.user@psychedelickc.org` yields `@sample.user:heartlandta.org`. Hold collisions, unsafe names and existing unlinked accounts for review. Preserve the existing binding after a rename. A replacement person with the same email cannot take the previous person's account.
3. Keep the issuer and connector ID fixed. [Google's stable user ID](https://docs.cloud.google.com/docs/authentication/token-types#user-id-tokens) underpins [Dex's subject](https://github.com/dexidp/dex/blob/v2.45.1/server/oauth2.go#L306-L313). The test checks the encoder against a signed Dex subject. Verify the real Directory member ID to Google subject correspondence and the actual Google connector before enabling writes. Do not use email or profile fields alone.
4. Grant homeserver admin only after a proven Google-to-Matrix binding and current board membership. A complete roster that removes a member removes the managed privilege. Keep the account, login association and messages. Preserve separately assigned and emergency administrators. Track confirmed grants only. Do not treat room power levels as server privileges or permit independent admin-room membership to restore a revoked grant.

## Test procedure

Run `nix build .#checks.x86_64-linux.matrix-login .#checks.x86_64-linux.platform` for the broker, timer contract, mocked Directory and policy tests. For the full round trip, use the binary from the pinned production container and Python with bcrypt, PyYAML, PyJWT and cryptography installed.

```sh
python3 -I -B tests/matrix-sso/verify.py /path/to/bin/dex /path/to/bin/nginx /path/to/conduwuit
```

The full test uses private temporary directories, local loopback listeners, synthetic users and two disposable Matrix databases. Federation is disabled. Dex substitutes a mock connector before startup. The test verifies initial password confirmation, repeat sign-in, recovery, changing permissions on existing sessions and successful sign-in to an automatically created account with no interactive username setup. It never contacts Google or a deployed server. Nix runs the broker test without an extra homeserver binary.

## Before any live release

* Review keyless access independently. Bind the Google reader to the approved workload only. Avoid user impersonation and domain-wide delegation. Verify actual Directory status and Workspace identity before a grant. The client cannot independently attest user suspension or customer identity beyond the group response.
* Import the existing Matrix SSO secret metadata before extending the deployment inventory. Keep client secrets, passwords, hashes and command output out of source, build products, backups of temporary files and logs. Back up the broker's durable identity state.
* Wire the real runner to authenticated snapshots and read back each result. Serialize with backup and deployment. Recheck uniqueness before create and link, reject a changed subject or account, and stop on partial success. Continuwuity's admin commands can print generated passwords or overwrite a subject mapping. The synthetic test discards output and uses a fresh dedicated database. Never replay its commands against a running deployment.
* Test the HTTPS issuer and callbacks through the actual edge, the Google Workspace client, private recovery, the selected Matrix clients, existing sessions, the bridge and the alert sender. Test removal while logged in. Alert on failed or stale synchronization and review the duration of outstanding grants during Directory outages. Protect the emergency account before switching. Back up and verify recovery before activating a separately reviewed release.
