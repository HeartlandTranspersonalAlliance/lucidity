# Applications and first launch

Lucidity runs apps on one host. The catalog in `nix/modules/apps/workloads.nix` declares workloads. The deployment inventory selects DNS names, image digests and enrollment state. A reviewed change goes through the [signed deployment process](gitops.md). Keep the initial production rollout private until the checks below pass.

## Podman and quadlet-nix

The locked [quadlet-nix](https://github.com/SEIAROTg/quadlet-nix) NixOS module is imported by [the Quadlet aspect](../modules/features/quadlet.nix). The [runtime module](../nix/modules/apps/runtime.nix) translates each enabled container declaration into a typed `virtualisation.quadlet.containers` entry and a corresponding `virtualisation.quadlet.networks` entry. Each container uses its network's generated `.ref`. The module writes the Quadlet files under `/etc/containers/systemd/` and tracks changes for NixOS activation. Podman generates the systemd units at boot and on daemon reload. Containers start under `multi-user.target`. Image auto-update stays off so the signed release controls every digest.

Run `nix build -L .#checks.x86_64-linux.applications` to check the NixOS service dependencies and parse the generated files with the pinned Podman generator. Inspect a running deployment with `sudo systemctl cat openpost.service` and `sudo podman network ls`. Edit the Nix catalog and inventories to change the generated units.

## Edge and credentials

The `compute` stage has no inbound rules. Use AWS Systems Manager for the first boot, local health checks and recovery. Only the approved `edge` stage enables the Nebula UDP endpoint and Cloudflare HTTPS ingress. Complete browser-based onboarding over Nebula after that stage, with the onboarding gates still closed to Cloudflare. See [private bootstrap and cutover](../tofu/README.md#private-bootstrap-and-cutover).

Nginx terminates TLS on 443, preserves the original host, replaces forwarded addresses and supports WebSockets and streaming uploads. Only the configured Cloudflare networks can supply the client IP. Configure Cloudflare for **Full (strict)** TLS, HTTPS redirects and caching bypass on dynamic hosts. TLS uses a shared ACME certificate with DNS validation. Grant the scoped DNS token zone read and DNS edit on the target zone. The bootstrap certificate may be self-signed until validation succeeds. Check renewal with `systemctl status acme-order-renew-apps.heartlandta.org.service`.

| Host | Service | Exposure |
| --- | --- | --- |
| apps.heartlandta.org | Nginx static content | Public |
| openpost.heartlandta.org | OpenPost on loopback 8090 | Mesh until enrolled |
| matrix.heartlandta.org | Continuwuity on loopback 8008 | Public federation outside bootstrap |
| bridge.heartlandta.org | OOYE web interface on 6693 | After explicit enrollment |
| ntfy.heartlandta.org | ntfy on loopback 2586 | Authenticated topics |

Prepare these AWS Secrets Manager JSON fields under `lucidity/production/`. Follow the runtime credential policy in `AGENTS.md`. Keep values out of source, diagnostics, deployments and the Nix store. The resolver stages private files under `/run/lucidity/secrets`. Restart the resolver and affected services together when rotating a credential so file bind mounts and systemd credentials pick up the new version.

| Secret | Fields | Required when |
| --- | --- | --- |
| `cloudflare` | `dns_api_token` | Production ACME |
| `openpost` | `jwt_secret`, `encryption_key` | OpenPost enabled |
| `matrix` | `registration_token` | Temporary Matrix enrollment |
| `matrix` | `alerts_access_token`, `alerts_room_id` | [Private Matrix alerts](operations.md#private-matrix-alerts) enabled in production |
| `ooye` | `registration`, `policy` | Bridge enabled, both JSON documents encoded as strings |

The local VM generates a disposable TLS keypair with a certificate at `/run/lucidity-tls/cert.pem`. It uses synthetic keys only. On the VM run `lucidity-app-health` to verify the TLS endpoints, service status, OpenPost database readiness and Matrix versions. For a host-side smoke check use `curl -fk --resolve test-apps.heartlandta.org:8443:127.0.0.1 https://test-apps.heartlandta.org:8443/` against the disposable VM. Production checks verify the CA chain.

## OpenPost

The [upstream image](https://openpo.st/docs/self-hosting/nixos) includes the scheduler, PostgreSQL 17 and local media. Its `all` command runs migrations on startup. Lucidity mounts `/srv/lucidity/openpost` at `/data`. Generate two independent, strong keys and retain both through upgrades and recovery. Lost encryption keys invalidate connected accounts.

Keep `openpost_public` false for Nebula-only operation. On an authorized admin workstation, resolve `openpost.heartlandta.org` to `100.96.0.1` using private DNS or a hosts entry. Use the normal HTTPS hostname and OpenPost login. This private route remains available if Access is unavailable. Production disables self-registration in both modes. Keep first startup private. Enroll the owner, confirm sign-in and a second factor, and check that public registration is blocked before any change to public access.

### Optional browser access through Cloudflare

1. Configure a dedicated self-hosted Access application for the entire `openpost.heartlandta.org` hostname. Use an [internal OAuth client](https://support.google.com/cloud/answer/15549945) in the `psychedelickc.org` Google organization and a dedicated [Google provider](https://developers.cloudflare.com/cloudflare-one/integrations/identity-providers/google/). Include only emails at exactly `psychedelickc.org` and require that login method in the same allow policy. Disable other login methods, bypass rules and service-token policies. Choose RS256 signing. Keep OpenPost's own authentication enabled.
2. Confirm the Google sign-in requirement at the edge. Cloudflare's [standard application token](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/application-token/) carries the verified email and user ID. The origin validates the [signed assertion](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/validating-json/), exact domain, issuer, application audience and time limits. The Access policy determines which login provider may issue that identity.
3. Set `openpost_access.team` to the team slug and `openpost_access.audience` to the dedicated application's 64-character lowercase hexadecimal AUD in the production inventory. Set `openpost_public` true only after provisioning both and promote through the signed release process. These identifiers are public configuration. Keep all credentials, cookies and JWTs out of Git and diagnostic output.
4. Confirm anonymous browsers receive an Access challenge and unauthorized users cannot reach OpenPost. Verify an eligible user can sign in to both layers. Check that registration remains closed and `/api/v1/internal/` returns 404 for authorized callers. Test the private Nebula route separately. Use `sudo /etc/lucidity/health` to check database readiness. Anonymous public probes skip OpenPost to avoid counting the login page as a healthy application.

The verifier runs behind an Nginx-only Unix socket. It refreshes signing keys over HTTPS every five minutes on demand and retries unknown signing keys after a short cooldown. Invalid identities, expired keys and verifier outages block browser traffic. For diagnosis use `systemctl is-active lucidity-openpost-access.service` and the sanitized Nginx status log. To return to Nebula-only operation, promote `openpost_public = false` before removing the Access policy.

Configure [provider applications](https://openpo.st/docs/self-hosting/integrations) for the production HTTPS origin and connect accounts. Check callbacks and test media fetches. Access can block unattended provider requests. Review those integrations separately before enabling them and avoid broad path exceptions. Nginx accepts up to 100 MiB for uploads. Cloudflare and provider limits also apply. Leave any previous scheduler disabled to prevent duplicate publishing.

### Signed media for providers

With production Access configured and enabled, `OPENPOST_MEDIA_URL` points to `https://apps.heartlandta.org/media`. OpenPost v9.48.1 generates [15-minute bearer URLs](https://github.com/getopenpost/openpost/blob/v9.48.1/apps/server/internal/services/publicurl/media.go) for provider downloads and readiness checks. Anyone with a valid link can read that file until expiry. The setting applies to all providers. The library, thumbnails, API and sign-in remain on the protected OpenPost host.

Before promotion, bypass caching at Cloudflare for this specific host and path, disable media transformations there and exclude signed URLs from logs. Keep the Access policy unchanged. The apps host accepts only GET and HEAD for a UUID with a matching JPG, PNG, WebP, MP4 or MOV suffix and exactly `exp` and `sig`. Nginx strips credentials and verifies the stored type by requesting HEAD from OpenPost before streaming. OpenPost checks the signature and expiry on both requests. Extensionless files and other formats fail closed.

Run `nix build .#checks.x86_64-linux.applications` for the loopback Nginx test with synthetic media. Before publishing, use a disposable image to check an anonymous signed HEAD and GET, a single byte range (206), and denial of missing, malformed, expired and altered links. Verify `Cache-Control: private, no-store` with no edge cache hits. Check the protected library separately and confirm anonymous browsers still face Access on OpenPost. Keep test links out of terminal history and reports. Disabling public Access in the inventory removes both the apps route and the media URL override.

Use `lucidity backup run` before image changes. The backup stops the service before copying bundled PostgreSQL. After a migration, restore the matching data snapshot, original keys and image digest together. Check a saved draft, its media and the queue before resuming delivery.

## Matrix and OOYE

Preserve the production server name `heartlandta.org` permanently and restore existing signing keys and database together. Verify both Matrix discovery documents on the apex site, the client versions endpoint and cross-server federation on 443.

Production mounts `/srv/lucidity/continuwuity-v22` at `/var/lib/continuwuity`. Follow the [schema 22 cutover](recovery.md#matrix-schema-22-cutover) before promoting the first generation that uses this path. The synthetic test VM still uses `/srv/lucidity/continuwuity`.

For a fresh private installation of Continuwuity v26.7.3, keep ingress closed and leave `matrix_bootstrap = false`. The [first-run service](https://github.com/continuwuity/continuwuity/blob/v26.7.3/src/service/firstrun/mod.rs) requires its own [first-account token](https://github.com/continuwuity/continuwuity/blob/v26.7.3/src/service/registration_tokens/mod.rs) and ignores configured file tokens until the first account exists. Handle the startup token privately on the host. Never copy the startup banner into tickets, command parameters or CI. Verify the first account belongs to the local admins room, retire the setup session and confirm that unauthenticated registration returns HTTP 403 with `M_FORBIDDEN`. Repeat the registration check after restart. Set up [private alerts](operations.md#private-matrix-alerts) only after the human administrator exists. Preserve the sender fields during any subsequent temporary registration window.

The optional native OOYE service starts only after `ooye_enabled` is true. The [3.8.3 package](../nix/pkgs/ooye.nix) migrates its database before loading dispatchers. It verifies the bot identity and appservice sender on startup. A file called `registration.yaml` is **JSON** at this revision. Store the full JSON document as a string in the `registration` field of the dedicated secret. Use fresh independent credentials, the `ooye` ID, sender `_ooye_bot`, exclusive anchored local `_ooye_` user and alias namespaces, ephemeral events, an empty invitation list, a 5,000,000-byte file limit and the following values.

| Field | Production value |
| --- | --- |
| `ooye.server_name` | `heartlandta.org` |
| `ooye.server_origin` | `http://127.0.0.1:8008` |
| `ooye.bridge_origin` | `https://bridge.heartlandta.org` |
| `url` | `http://10.89.2.1:6693` |
| `socket` | `6693` as a number |

Before starting OOYE, take a verified backup. Rehearse against an isolated copy. Check the existing appservice IDs and reserved users. Use a host-local, one-shot Continuwuity maintenance process with the normal instance stopped. Pass the Matrix fields through a private tmpfs configuration with command output and container logging disabled. Keep Discord credentials, web settings and pairing policy out of the appservice registration. Verify sender identity and signing keys after restart. Never paste a registration into chat. The sender has no interactive password.

Store the separate `policy` field as a JSON string in the same secret. Include the exact `guild_id`, Matrix `space_id` and two objects keyed by Discord channel ID. The `rooms` object identifies one Matrix room per channel. The `channels` object specifies `private_test`, `read_only` (Discord to Matrix only), `chat` or `announcement`. Use empty objects to disable delivery. A private test runs alone by default. To retain one locked test alongside community channels, set `retain_private_test` to the boolean `true`. Omit it when running only community channels, only the test or no pairs. Multiple test pairs are rejected. The test always keeps its own invite-only Matrix membership and locked Discord permissions. Keep all IDs out of the public repository. After a change, verify the current secret version, refresh the service credentials in a controlled maintenance window and check the observed policy without logging identifiers.

Discord announcement channels are one-way by default, even with `chat`. Assign `announcement` to at most one exact pair to enable two-way messages. Check that the Discord channel is type 5, is not the server rules channel and allows everyone to view and send. Grant the bot a direct channel overwrite for viewing, sending and managing webhooks. Also allow reading history, adding reactions and attaching files. Removing the direct posting or webhook grant blocks outbound delivery even if an old webhook exists. Confirm both directions against the live permissions after changes. The mode preserves existing Matrix posting levels and keeps bridged Discord senders at power level 50 for moderated announcements. It does not publish announcements to following servers.

Use owner-only installation and manual links. Set `receive_presences` to false and enable the Server Members and Message Content intents. For first installation the Discord application owner uses **Set up self-service** on the private management site. For a registered installation, use **Log in with Discord** and select the existing server. Check the guild and zero server-wide permissions. Use the same browser for the Discord manager login and the Matrix owner's one-time sign-in link. The owner must invite the bot directly to each approved space and unencrypted room and grant it power level 100 in those targets. Link the space first. Linking limits history to joined members, prohibits guest access and restricts invitations. Keep automatic room creation, thread bridging, message history import and mass mentions disabled. The overlay rejects unexpected guilds, channels and room pairs. Never invite the bot to staff, internal, alert or administration rooms.

Start with an invite-only room and a locked text channel. Deny View Channel to everyone and grant the bot access explicitly. Discord administrators retain access. Test a synthetic message, edit, reaction and small attachment both ways. Verify the separate rooms remain untouched. Review the audience and community notice before replacing the test policy. Keep the management UI on the mesh. The public appservice paths stay blocked. Only the Continuwuity container network can reach the raw callback port. Back up `/srv/lucidity/ooye/ooye.db`. The registration symlink resolves only at runtime.

### Matrix sender pictures

For each new message in a writable pair, OOYE reads the joined sender's current room profile during its normal permission check. A room-specific picture takes precedence. Profile changes apply on the next send. Edits leave past Discord pictures alone. Missing, unreadable or unsupported pictures fall back to the webhook default. Use PNG, JPEG or WebP up to 5,000,000 bytes and 16 megapixels.

Discord can fetch only a metadata-stripped 128 × 128 PNG at a random, room- and member-specific URL under `https://apps.heartlandta.org/avatars/`. Anyone with that link can fetch the copy for up to 15 minutes after the last send using it. Downloads never renew a link. Discord may keep its own copy. The cache holds at most 192 pictures in memory and clears on restart. Keep URLs out of logs and support tickets.

Nginx sends only exact GET and HEAD requests to the dedicated loopback listener on port 6694. It cannot request an image from Matrix. The management interface, appservice and original files stay off this route. Verify the listener and missing-link response after deployment, then check the author picture on a new message in the isolated test pair. Other off-mesh media retrieval requires separate review.

## Add an application

Define an entry under `lucidity.apps`. Use a unique short lowercase name, hostname, port and slot. Review the generated Cloudflare records for enabled apps in the infrastructure plan. Static roots can be Nix packages or directories. Set `enable = false` to remove an app from the active catalog while retaining any state on disk.

For a private image, add the full ID `lucidity/production/example` to `reserved_secrets` and configure `ecr_apps` in the production inventory as described in [infrastructure setup](../tofu/README.md#provision-a-future-application). Apply the reviewed change at the current infrastructure stage. Populate the secret, verify IAM access, then run the first application build without automatic dispatch. Add matching `workloads.example` entries to both inventories using the resulting `repository`, `version` (full commit SHA), `digest` and `platform` (`linux/amd64`). The local VM has no production identity, so keep private ECR apps disabled there. The following example belongs inside the catalog and uses its existing `pinned` helper.

```nix
example = {
  enable = environment == "production";
  kind = "container";
  image = pinned "example";
  slot = 3;
  port = 8091;
  containerPort = 8080;
  hostname = "example.heartlandta.org";
  healthPath = "/health";
  statePath = "/srv/lucidity/example";
  dataMount = "/data";
  secretFiles.api = {
    secretId = "lucidity/production/example";
    key = "api_key";
  };
  environment.API_KEY_FILE = "/run/secrets/api";
};
```

ECR pulls use the instance role and Amazon ECR credential helper on the host. Each container has an isolated Podman network, its own mapped user range and no Linux capabilities. The image must support an unprivileged numeric user, default UID 1000. Keep its slot stable because it determines file ownership and gateway address. State paths are backed up by default. Set a service memory limit and test capacity before adding more workloads to the 4 GiB host.

Native services and scheduled jobs use an absolute `command`, private service account and systemd credentials in `$CREDENTIALS_DIRECTORY`. Optional `database = true` provisions PostgreSQL 17 with a local peer-authenticated database and `PGHOST`, `PGDATABASE`, `PGUSER`. Optional `cache = true` provides a private Redis socket at `$REDIS_SOCKET`. Neither service is needed for the default catalog.

```nix
lucidity.apps.report = {
  kind = "timer";
  schedule = "Mon *-*-* 06:00:00 UTC";
  command = "${pkgs.hello}/bin/hello";
};
```

Use `lucidity apps list` for the active catalog and `lucidity logs openpost` for recent unit logs. For scheduled job output use `journalctl -u report.service`. Verify the new app with `lucidity-app-health`, run the VM checks, then test a reboot and isolated restore before routing production traffic.

## Propose an image update

Run **Propose workload image** on Lucidity's `main` branch with the catalog app name and an exact release tag. The example uses the initial release and exits without changes if the pin is current.

```console
gh workflow run image-update.yml --ref main -f app=openpost -f version=v9.48.1
```

The resolver accepts only matching reviewed workload entries in both inventories. It reads public Docker Hub or GHCR manifests using Buildx and checks for Linux AMD64. An ECR update requires an immutable 40-character commit tag, the matching `ecr_apps` entry and the main-only `AWS_INFRA_PLAN_ROLE_ARN`. The workflow reads ECR metadata, checks the digest against any supplied `expected_digest` and proposes only the two inventory edits. Review the source release, tests and data compatibility before merging. Promotion still requires separate approval and a maintenance window.

The proposal uses the existing `MERGE_QUEUE_TOKEN` when configured. Scope it to Lucidity contents and pull request writes so the PR triggers validation. With the default GitHub token, enable Actions PR creation in repository settings and confirm required checks run before merge.

To request updates from an application repository, call the reusable workflow on pushes to its protected `main` branch. Pin the workflow to a reviewed Lucidity commit. Supply the matching infrastructure outputs as variables. Optional dispatch requires a credential restricted to Lucidity with GitHub Actions write access. This scope can dispatch other workflows too, so use manual dispatch for less-trusted source repositories. The publishing runner never receives the dispatch token.

```yaml
on:
  push:
    branches: [main]
permissions:
  contents: read
  id-token: write
jobs:
  image:
    uses: HeartlandTranspersonalAlliance/lucidity/.github/workflows/build-app.yml@REVIEWED_COMMIT_SHA
    with:
      repository: ${{ vars.ECR_URL }}
      role: ${{ vars.ECR_PUSH_ROLE_ARN }}
      propose_update: true
    secrets:
      lucidity_dispatch_token: ${{ secrets.LUCIDITY_DISPATCH_TOKEN }}
```

Omit `propose_update` and the secret for a build-only run. If dispatch fails after a successful push, submit the recorded full commit SHA and digest manually to `image-update.yml`. ECR tags are immutable.
