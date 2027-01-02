# Signed GitOps deployments

Production runs one NixOS system named `lucidity`. A push to `main` creates a candidate. Operators approve the exact release separately. EC2 pulls the approval every five minutes. The local `lucidity-test` VM has no production reconciler.

## Establish trust once

1. Protect `main` and restrict the GitHub `production` environment to that branch. Require an independent reviewer, prevent self-review and restrict bypass. Review changes to workflows, SSM documents and the Nix deployment code as privileged code.
2. Use the infrastructure foundation outputs to set these environment variables in GitHub.

   | GitHub variable | Source |
   | --- | --- |
   | `LUCIDITY_QUALIFIED_REVISION` | Set only after reviewing a [completed 72-hour run](operations.md#qualifying-changes-in-capacity-or-services). Leave unset for the initial host profile and during an OOYE waiver. |
   | `LUCIDITY_OOYE_WAIVER_REVISION` | Leave unset normally. For an [approved OOYE-only exception](operations.md#single-commit-ooye-exception), use the full candidate commit ID and remove it after the approved operations. |
   | `AWS_RELEASE_ROLE_ARN` | `github_release_role_arn` |
   | `LUCIDITY_RELEASE_BUCKET` | `release_bucket` |
   | `LUCIDITY_RELEASE_KEY` | `release_key_arn` |

3. Configure `CACHIX_AUTH_TOKEN` for the trusted build job. The public `lucidity` cache must contain the signed Nix closure. Keep all mutable state and credentials out of artifacts, derivations and cache paths.
4. Publish the first approved generation using the procedure below. Provision the official Determinate AMI with the compute stage, wait for the data volume attachment and check the instance is online in Systems Manager. Prepare the runtime secret references, Nebula enrollment and DNS validation prerequisites before activation.
5. As an authorized operator, invoke the fixed `lucidity-production-bootstrap` SSM document against that exact instance. Verify the document revision and instance ID. Do not invoke an arbitrary shell document from the publisher. Bootstrap checks the KMS signature first, locates the attached Nitro EBS device by the exact volume ID and initializes ext4 only on an unmounted, unpartitioned disk without filesystem signatures. It preserves an existing `LUCIDITY_DATA` filesystem. It writes the nonsecret deployment coordinates to `/var/lib/lucidity-bootstrap/environment` under root ownership.
6. Inspect `sudo journalctl -u lucidity-bootstrap.service` through SSM. The transient service owns the switch and can outlive an agent restart. Verify Systems Manager access, run `sudo lucidity status`, check application health, and test a controlled reboot before exposing the public edge. If a trial returns to the vendor system, resolve the cause, approve a new release if the previous one was quarantined and repeat the fixed document. Never clear the anti-replay state to force a retry.

First boot requires outbound access to SSM, KMS, S3, GitHub, the Nix caches, the container registries and application dependencies. The document runs Python, AWS CLI v2, util-linux and e2fsprogs from pinned Nixpkgs. Keep the provisioning pin's boot mode compatible with the machine. A generation built for another firmware mode needs a separately planned replacement host. Managed generations disable EC2 user-data replay.

## Promote a validated release

Select a revision with a pinned regional AMI and an explicit boolean `ami.efi`. Its firmware mode must match the selected main checkout. Use a successful **push** run of `validate.yml` on `main`. The `lucidity-release` artifact must contain `release.json` with the Git revision, exact Nix store path and digest-pinned image map. Run these commands from the project checkout with the GitHub CLI authenticated.

```console
gh run list --workflow validate.yml --branch main --event push --status success
nix run .#lucidity -- deploy VALIDATION_RUN_ID
```

In the **Promote Lucidity** run, review the candidate summary, source diff and test results before approving the production job. If the candidate has expired, produce a fresh validated build. For any kernel, initrd, container image or schema change, first schedule maintenance, test a coordinated restore and verify that the previous software can use the resulting data. Take a fresh backup and supply `--maintenance` on the deployment command. The reconciler detects changes in kernel, initrd and image references. Operators must identify migrations in native services during review.

The promotion job uses the current protected tooling, checks candidate ancestry and assumes the AWS signing role with OIDC. It signs the canonical JSON manifest with the dedicated asymmetric KMS key, creates `releases/<promotion-run-id>.json` once, then conditionally advances `channels/production.json` in the versioned bucket. The promotion run ID is the sequence number. If another promotion wins the race or a run stops between writes, review the current channel and start a fresh promotion. A re-run of an existing workflow retains its old ID.

## Verify activation and recover

```console
sudo lucidity status
sudo journalctl -u lucidity-gitops.service -n 100
sudo systemctl start lucidity-gitops.service
sudo /etc/lucidity/health
```

The instance role can read and verify releases. The host rejects invalid signatures, older sequences, conflicting approvals and quarantined releases. A temporary garbage-collection root protects the candidate during substitution. The host verifies the Lucidity Cachix signature on the exact system output, including previously cached paths. It checks architecture, firmware and pinned images before arming a local watchdog. Only a healthy system becomes the boot default. The trial checks SSM, nginx, monitoring, disk identity, mesh, running Podman images and application probes. After approved boot changes, reboot explicitly in the maintenance window and check the running kernel, SSM and applications again.

The deployment journal on the data disk stores the sequence floor, pending transaction, quarantine and the three most recent distinct healthy closures. Local garbage-collection roots retain these closures. An activation failure immediately restores the previous system. A transient eight-minute guard and the next reconciliation handle interrupted trials. A failed sequence remains blocked until a newer approval arrives. Reach a broken host through SSM and inspect the journal before another rollout.

For the [Matrix schema 22 cutover](recovery.md#matrix-schema-22-cutover), promote only a generation with separate storage and the startup guard. The digest-only update still points both images at the same database. The maintenance flag leaves automatic recovery enabled.

For an ordinary rollback, approve a previously successful validation run through the same workflow. This creates a new signed sequence.

```console
nix run .#lucidity -- rollback PREVIOUS_VALIDATION_RUN_ID
```

If the control plane is unavailable, `sudo lucidity-gitops rollback` selects the preceding local generation and quarantines the displaced release. Reconcile Git and the signed channel afterward. A generation switch cannot undo a database migration. If data is incompatible, isolate the host, stop writers, restore a matching backup and only then use the rollback maintenance flag. Never approve an automatic trial across an irreversible migration.

## Reclaim root storage

System profiles can retain additional generations. After a successful reboot and verified backup, inspect `sudo lucidity-gitops status`. Defer cleanup if there is a pending trial, quarantine or recovery operation. Acquire the shared lock with `sudo flock -n /run/lock/lucidity-gitops.lock bash` and keep it for the entire cleanup. Review the following inside that shell.

```console
nix-env --profile /nix/var/nix/profiles/system --list-generations
readlink -f /run/booted-system /run/current-system /nix/var/nix/profiles/system
ls -l /nix/var/nix/gcroots/lucidity/ /nix/var/nix/profiles/system-*-link
```

Keep the booted, active and default systems, all three healthy history entries and any required recovery generations. Remove only individually reviewed obsolete generation numbers using `nix-env --profile /nix/var/nix/profiles/system --delete-generations NUMBER`. Refresh GRUB with `/run/current-system/bin/switch-to-configuration boot`. If that succeeds, review `nix-store --gc --print-dead` before running `nix-store --gc`. Exit the shell to release the lock. Leave application volumes and rollback roots intact.

Run `python3 -B tests/test_gitops.py` for offline publication, signature, replay, disk, health, interruption and rollback tests. The simulated checks cannot establish live IAM, AMI, firmware, cache or restore readiness.
