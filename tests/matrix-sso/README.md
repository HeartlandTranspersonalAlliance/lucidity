# Matrix sign-in rehearsal

This isolated test exercises Google sign-in, manual account linking and independent emergency access. It leaves deployed authentication settings unchanged. It needs no live Workspace or homeserver access.

## What a member sees

Choose the homeserver `heartlandta.org` in an OAuth-capable Matrix client. The browser continues to the sign-in service. **Sign in with Google** is the primary action. The secondary emergency option requires private operator access and separate credentials. It does not use a Google password.

The internal Google client and [Dex hosted domain check](https://dexidp.io/docs/connectors/google/) must both restrict sign-in. The allowed Workspace domains are `psychedelickc.org`, `heartlandta.org` and `safejourneysanctum.org`. People signing in with Google keep ordinary accounts. Room and space permissions are independent of homeserver administration.

[Continuwuity 26.11.1](https://github.com/continuwuity/continuwuity/blob/v26.11.1/docs/authentication/oidc.mdx) enforces OAuth-only login when delegated authentication is enabled. Clients requiring the legacy Matrix password flow cannot start new sessions. For an existing Matrix account, select the existing username and confirm the old password once on the homeserver. Keep `prompt_for_localpart` enabled. Never auto-claim an occupied name. Keep an independent operator recovery path if the broker fails.

## Manual account setup

Confirm each person's intended `@username:heartlandta.org`, verify the matching Google identity and check for collisions. Keep the emergency administrator separate. New Google-only users should need no separate Matrix password. An existing account holder confirms their old Matrix password once to retain their account. Verify that repeat sign-in opens the same account and that it has no homeserver administrator access. Keep the issuer and connector ID stable. Never infer account ownership from an email address alone.

## Test procedure

Run `nix build .#checks.x86_64-linux.matrix-login .#checks.x86_64-linux.platform` for the broker rehearsal and platform checks. For the full round trip, use the binary from the pinned production container and Python with bcrypt, PyYAML, PyJWT and cryptography installed.

```sh
python3 -I -B tests/matrix-sso/verify.py /path/to/bin/dex /path/to/bin/nginx /path/to/conduwuit
```

The full test uses a private temporary directory, loopback listeners, synthetic users and a disposable Matrix database. Federation and public registration are disabled. Dex substitutes a mock connector before startup. The test checks password confirmation, repeat sign-in and independent recovery. It verifies that the first ordinary account stays non-admin after linking and that only the recovery administrator can use the admin endpoint. It never contacts Google or a deployed server. Nix runs the broker test without an extra homeserver binary.

## Before any live release

* Import the existing Matrix SSO secret metadata before extending the deployment inventory. Keep client secrets, passwords, hashes and command output out of source, build products, backups of temporary files and logs. Back up the broker's durable identity state.
* Test the HTTPS issuer and callbacks through the actual edge, the Google Workspace client, private recovery, the selected Matrix clients, existing sessions, the bridge and the alert sender. Protect the emergency account before switching. Back up and verify recovery before activating a separately reviewed release.
