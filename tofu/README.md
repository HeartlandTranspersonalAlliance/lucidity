# Lucidity production infrastructure

The locked Terranix outputs `infra` and `state` render portable OpenTofu JSON. The
operator command copies the matching modules, locked providers and bootstrap
script into an isolated directory for each invocation. The VPC, one public subnet
and one host are dedicated to Lucidity in `us-east-2`. Local development uses the
NixOS VM. There is no AWS test stack.

Run the offline application checks and the provider-backed mock plans from the
repository root. The latter fetches providers but needs no AWS or Cloudflare access.

```sh
nix flake check --no-write-lock-file
nix run .#lucidity -- infra check
```

## Prepare the state and deployment contract

Inventory the existing state bucket, OIDC provider, hosted zone, DNS records,
secrets metadata, retained disks and other Lucidity resources before applying
anything. The new deployment exclusively uses
`lucidity/production/nixos.tfstate`. Leave legacy state and shared resources under
their current owner. Resolve naming collisions by explicit review before the
foundation plan. Never silently import existing resources or point the new graph
at a legacy state key.

Reuse the protected state bucket if it exists. For a new account only, an
authorized operator can bootstrap the separate state stack with short-lived
credentials and the default Nix development shell. Review the plan before apply.
Keep the local state private until migrating it to the new bucket.

```sh
umask 077
mkdir -p .lucidity/state
cp "$(nix build --no-link --print-out-paths .#state)" .lucidity/state/config.tf.json
cp -R tofu/modules .lucidity/state/
cp tofu/state.lock.hcl .lucidity/state/.terraform.lock.hcl
cd .lucidity/state
jq 'del(.terraform.backend)' config.tf.json > local.tf.json.tmp
mv local.tf.json.tmp config.tf.json
tofu init -lockfile=readonly
tofu plan -out=bootstrap.tfplan
tofu show bootstrap.tfplan
# After review
tofu apply bootstrap.tfplan
tofu output -raw state_bucket_name
```

Return to the repository root. Restore the unmodified `.#state` JSON with the
same copy command. Configure the resulting bucket in a private copy of
[the backend example](examples/backend.state.s3.tfbackend.example), then run
`tofu -chdir=.lucidity/state init -migrate-state -backend-config=backend.tfbackend`
with that file in `.lucidity/state`. Verify the remote copy. The bootstrap stack
has a distinct state key. The deployment expects a pre-existing GitHub OIDC
provider in the same account.

With authorized read-only EC2 access, run
`nix run .#lucidity -- infra ami-discover production`. Choose a recent compatible
candidate. Review and commit its `id` and `efi` under `ami` in
[the production contract](../deployments/production.json). A null ID blocks
compute. Planning verifies the precise image ID, publisher `535002876703`,
epoch 1, x86_64, HVM, ENA, EBS and boot mode. Recheck monthly and rotate the
provisioning pin before [vendor deprecation](https://github.com/DeterminateSystems/nixos-amis).
Changing this pin leaves the running instance intact. Compare `boot_ami` to the
recorded launch ID. Keep the boot mode compatible with the running hardware.

### Initial Ohio candidate

[Determinate's x86_64 US commercial publish job](https://github.com/DeterminateSystems/nixos-amis/actions/runs/51452814738/job/158998272598)
registered and made `ami-0b00e929f7b527af9` public in `us-east-2` on 2026-12-23.
The source label is `determinate/nixos/epoch-1/27.05.20261216.23bf328-x86_64-linux.51452814738-1`.
The publisher scheduled deprecation for 2027-03-23 at 22:38 UTC.
The [image builder](https://github.com/NixOS/nixpkgs/blob/23bf3288d87fd6d46b0f2ef6e7050b770839f5d6/nixos/maintainers/scripts/ec2/amazon-image.nix)
uses [the x86_64 BIOS default](https://github.com/NixOS/nixpkgs/blob/23bf3288d87fd6d46b0f2ef6e7050b770839f5d6/nixos/modules/virtualisation/amazon-options.nix).
Confirm the exact ID, current availability and firmware using the authenticated
EC2 lookup before provisioning. A vendor log alone cannot establish current
availability. The `refresh.yml` workflow needs the repository variable
`AWS_INFRA_PLAN_ROLE_ARN` from the foundation output and a matching OIDC trust.

## Foundation and identity

Set `AWS_STATE_BUCKET_NAME`, `EXISTING_GITHUB_OIDC_PROVIDER_ARN` and
`CLOUDFLARE_ZONE_ID` to the reviewed identifiers. Run these commands in order on
a clean checkout of reviewed main using a short-lived operator role. Apply only
after reviewing the summary and the exact plan.

```sh
nix run .#lucidity -- infra plan production foundation
cat .lucidity/plan/summary.json
nix run .#lucidity -- infra apply production foundation
nix run .#lucidity -- infra output production
```

Keep local plan files private. Changes to IAM, foundation resources and
optional first-party registries require the corresponding operator role.
When updating foundation resources on a running host, plan its current stage.
Returning to foundation would remove compute and is blocked.

The original [launch profile](../docs/operations.md#advisory-launch-test)
permits compute, edge and signing with no `LUCIDITY_QUALIFIED_REVISION`.
Keep the protected production environment and an independent reviewer. For
a different profile, set the variable to the full commit ID of the approved
72-hour soak in the protected environment or the local operator shell.
Once set, ancestry and capacity checks apply to every candidate.

Set the same three identifiers in GitHub Actions repository variables. Map
outputs as follows.

| OpenTofu output | GitHub variable |
| --- | --- |
| `github_infra_plan_role_arn` | `AWS_INFRA_PLAN_ROLE_ARN` |
| `github_infra_apply_role_arn` | `AWS_INFRA_APPLY_ROLE_ARN` |
| `github_release_role_arn` | `AWS_RELEASE_ROLE_ARN` |
| `release_bucket` | `LUCIDITY_RELEASE_BUCKET` |
| `release_key_arn` | `LUCIDITY_RELEASE_KEY` |

Verify [immutable GitHub OIDC subjects](https://docs.github.com/en/actions/reference/security/oidc) are enabled for the repository.
The exact prefix is `repo:HeartlandTranspersonalAlliance@256628390/lucidity@1333819830`.
The planning role requires the suffix `:ref:refs/heads/main`. Apply and release
require `:environment:production`. All three require audience `sts.amazonaws.com`.
If these differ after a transfer, review both numeric IDs and the subject setting
before updating trust. Do not broaden the condition to a wildcard. The planning role
trusts only main. Require main and independent review without self-approval on
the `production` environment for infrastructure apply and signed promotions.
Give planning a read-only zone token via the `CLOUDFLARE_PLAN_TOKEN` Actions
secret. Store the zone-scoped edit token as `CLOUDFLARE_API_TOKEN` only in the
protected environment. The origin uses a separate runtime DNS-01 credential.
Verify Cloudflare Full (strict) TLS and HTTPS redirection before enabling edge.
The stack does not modify zone-wide settings, apex records or mail.

For optional first-party images, set `ecr_apps` to a map such as
`{"forum":"owner/repository"}`. Match the exact GitHub OIDC subject, using
`owner@owner-id/repository@repo-id` for immutable subjects. Each source main
branch can push to its own immutable `lucidity/apps/<name>` repository. Give
the build workflow the corresponding `ecr_push_roles` and `ecr_urls` outputs.
The host gets pull access only. Application releases still require reviewed
digest pins. The planning role can read image metadata only for configured
repositories. DNS records follow the enabled web applications plus the mesh
hostname. Runtime secret names come from app declarations and the eight
reserved services. Disabling an app never authorizes deleting a live secret.

## Provision a future application

For apps already enabled on the first deployment, foundation creates all
declared secret containers. No DNS records or ingress are created until edge.
For later additions to an existing host, prepare credentials before enabling
the app.

1. Add the full ID to `reserved_secrets` in the production JSON. For example,
   `"reserved_secrets": ["lucidity/production/forum"]`. Add any `ecr_apps`
   entry in the same change. Keep the new app disabled or undeclared.
2. Use the short-lived operator role and an exact saved plan at the stack's
   **current** stage. If already public, use `infra plan production edge` and
   `infra apply production edge`. The Cloudflare provider needs a read-capable
   `CLOUDFLARE_API_TOKEN` to refresh existing records. Check that the plan adds
   only the intended secret metadata, scoped IAM grants and optional registry.
   CI cannot provision its own permissions.
3. Populate the JSON fields through the approved runtime secret process.
   Keep this ID reserved through app retirement to preserve the secret.
   Publish the first immutable image if relevant. Enable the app with its
   credential references and exact image digest. Promote the approved host
   configuration, verify local health and TLS via SSM, then request a separate
   `edge` plan and approval to add the new DNS record.

### Adopt the existing Matrix SSO secret

The operator tooling includes [the root import](matrix-sso.tf) when the
runtime contract references `lucidity/production/matrix-sso`. At `edge`,
OpenTofu looks up its generated ARN by name using metadata only. The
existing secret must match the declared storage key and metadata. For the
staged secret only, the import may show one exact update alongside the import.
It adds the missing `ManagedBy=OpenTofu` tag to the production and project
tags and records the provider defaults for deletion recovery (30 days) and
forced replica overwrite (false). Reject any other difference or unknown
value. No version or payload belongs in the plan.

For this one-time adoption, a short-lived operator can scope the plan to the
host policy and its dependencies. Use the same reviewed checkout, state
configuration and nonsecret identifiers as above. The target excludes
Cloudflare records. Keep the normal qualification checks, including a
[single-commit OOYE exception](../docs/operations.md#single-commit-ooye-exception)
only if separately approved.

```sh
TF_CLI_ARGS_plan='-target=module.deployment.aws_iam_role_policy.host' \
  nix run .#lucidity -- infra plan production edge
cat .lucidity/plan/summary.json
```

Expect an import of `module.deployment.aws_secretsmanager_secret.runtime["matrix-sso"]`
with only the metadata defaults above if needed, and only the addition of
its ARN to the host's existing TLS-only read grant.
The plan guard rejects unrelated writes during adoption. After review,
use `nix run .#lucidity -- infra apply production edge` with the exact saved
plan. CI has no permission to change the host policy. Verify a full, untargeted
edge plan through the normal read-only planning workflow afterward. The
declaration is inert once the resource is in state.

## Private bootstrap and cutover

1. Populate the empty Secrets Manager containers under `lucidity/production/`
   for all enabled applications and platform services via the approved operator
   process. Use runtime dynamic references through `asm-exec`. Keep resolved
   values out of OpenTofu, user data, Nix, Git, shell arguments and SSM requests.
   See [application credentials](../docs/applications.md). The DNS-01 runtime
   token must already work during private activation, before A records exist.
2. Dispatch **Production infrastructure** from main for `compute`. The workflow
   defaults to plan only. Request apply for a separately approved saved plan.
   Verify the actual launch image, IMDSv2, encrypted gp3 volumes, EIP assignment
   and SSM Online status. There are no ingress rules at this stage.
3. Promote a validated main closure through **Promote Lucidity**. Ensure the
   signed channel exists. The instance can verify releases and read envelopes
   but cannot sign or publish. Use `infra output production` to identify the
   instance and bootstrap document. An authorized operator runs the fixed
   document once, targeting the exact instance and reviewed document version.
   Use `instance_id`, `bootstrap_document_version` and `bootstrap_document_hash`
   from the outputs. Verify them against the approved deployment. The operator
   needs `ssm:SendCommand` on the exact document and instance plus invocation
   status and Session Manager permissions. Neither CI nor the host can invoke it.

```sh
aws ssm send-command --region us-east-2 --instance-ids "$INSTANCE_ID" \
  --document-name lucidity-production-bootstrap --document-version "$DOCUMENT_VERSION" \
  --document-hash-type Sha256 --document-hash "$DOCUMENT_HASH"
```

4. Check command completion and `journalctl -u lucidity-bootstrap` if the agent
   restarts during activation. Confirm the exact data volume ID, `LUCIDITY_DATA`
   mounted at `/srv/lucidity`, the activated system, application health and TLS.
   Use SSM for private onboarding. The mesh cannot receive connections until edge.
   An authorized operator can forward TLS through the Session Manager plugin
   and probe the real origin while preserving certificate and hostname checks.

```sh
aws ssm start-session --region us-east-2 --target "$INSTANCE_ID" \
  --document-name AWS-StartPortForwardingSession \
  --parameters '{"portNumber":["443"],"localPortNumber":["9443"]}'
# In a separate terminal
curl --fail --connect-to openpost.heartlandta.org:443:127.0.0.1:9443 \
  https://openpost.heartlandta.org/api/v1/ready
```

   Keep OpenPost mesh-only until enrollment finishes. For normal browser-based
   enrollment after edge, follow [the application guide](../docs/applications.md).
   Initialize Restic on the host with
   `sudo lucidity backup init` once, then test backup, check and isolated restore.
   AWS Backup selects the instance and attached volumes daily at 05:00 UTC,
   retaining seven recovery points. A separate encrypted, versioned S3 bucket
   stores application backups. Keep an offline recovery key.
5. After separate DNS approval, apply the `edge` saved plan. Check each explicit
   DNS record, HTTPS endpoint and Matrix delegation. Only port 443 from the
   configured Cloudflare CIDRs and UDP 4242 for the DNS-only mesh are allowed
   inbound. Public SSH and raw app ports remain closed.
6. Use the protected `quarantine` stage to withdraw the managed records and
   ingress while keeping SSM, the host, its EIP, disks and backups. The wrapper
   rejects replacement plans and all other deletions. No stage destroys the
   server. Recovery or retirement requires a separate reviewed procedure.
