# Lucidity

Lucidity runs Heartland Transpersonal Alliance applications on **one NixOS EC2 instance**. Git defines the host, workloads, network, routing, backups and release policy. GitHub builds candidates off-host. Production periodically pulls the latest approved release.

This is a new installation. There is no in-place upgrade from the AlmaLinux, bootc and Coolify deployment. Leave old state and infrastructure untouched. OpenPost starts empty. The existing website stays on `heartlandta.org`.

## The platform

| Concern | Implementation |
| --- | --- |
| Compute | [Determinate NixOS AMI](https://github.com/DeterminateSystems/nixos-amis), x86_64, `us-east-2`, one `t3a.medium` with 2 vCPUs, 4 GiB RAM and standard CPU credits |
| Storage | Encrypted gp3, 40 GiB root and a separate 60 GiB filesystem mounted at `/srv/lucidity` |
| HTTP | Explicit Cloudflare hostnames, Nginx, ACME DNS-01, WebSockets and streaming uploads |
| Applications | Podman units generated with [quadlet-nix](https://github.com/SEIAROTg/quadlet-nix), systemd services and timers, static content, optional PostgreSQL and Redis |
| Access | Nebula lighthouse and relay, mesh SSH and Systems Manager recovery |
| Operations | Persistent journald, Prometheus, probes, Alertmanager, authenticated ntfy, AWS Secrets Manager |
| Recovery | NixOS generations, encrypted Restic backups to S3 and daily AWS Backup |
| Test | A local 2-core 4 GiB NixOS VM with synthetic data and `test-` hostnames. No cloud test stack |

At 730 hours per month a rough starting estimate is $39 for instance time, gp3 and one public IPv4 address. Verify regional pricing before launch. Budget separately for backups, traffic, DNS, monitoring, KMS, Secrets Manager, registry, CI and cache usage. One machine means planned outages during maintenance and recovery. The on-host alerting stack also goes down with the host.

## Work locally

Use x86_64 Linux with a recent Nix supporting flakes. VM tests need KVM. The real-image VM also needs outbound registry access. Enter the shell from a checkout, then run the checks you need.

```sh
nix develop
lucidity apps list
lucidity check
lucidity infra check
lucidity vm start
```

`lucidity check` runs the flake checks including a hermetic VM test. `lucidity infra check` validates both generated OpenTofu roots and exercises mocked providers. `lucidity vm start` starts an interactive local guest with loopback HTTPS forwarding on port 8443. The VM auto-logs in as root and contains synthetic data. Keep it private.

```sh
bash scripts/soak.sh smoke
lucidity vm load
lucidity matrix check
lucidity vm soak
```

The smoke test exercises the real pinned images. The five-minute load test is advisory for the initial `t3a.medium` deployment. A change to capacity or the workload set requires a reviewed 72-hour VM report. The [Matrix check](docs/guides/matrix-discovery.md) verifies both public discovery responses and the apex site. See [qualification and operations](docs/operations.md). No command above applies infrastructure.

## Release path

1. Change the [app catalog](nix/modules/apps/workloads.nix) or another module. Update [test](deployments/test.json) and [production](deployments/production.json) in the same review. A reusable GitHub build workflow publishes first-party images to ECR and can request a digest update PR. Review vendor image updates the same way.
2. GitHub checks the locked flake, runs the tests and builds the system. A successful push to main also exercises the local VM and publishes the immutable system closure to Cachix. Check the validation run and load-test evidence.
3. An operator requests promotion with `lucidity deploy RUN_ID`. A protected GitHub environment gates release signing with AWS KMS. An S3 channel points to the signed desired state. Production checks it every five minutes, verifies the approval, substitutes signed paths, activates and probes the system. A failed trial rolls back and is quarantined.
4. Use `sudo lucidity status` and `sudo lucidity logs openpost` on the host. Approve a prior successful validation run with `lucidity rollback RUN_ID`. Database changes require a separate data recovery decision.

## First launch

Start with [operations and qualification](docs/operations.md). Follow the [infrastructure runbook](tofu/README.md) for state, OIDC and the foundation, then the [GitOps runbook](docs/gitops.md) for protected releases and bootstrap. Use [application enrollment](docs/applications.md) before turning on public access. Rehearse [recovery](docs/recovery.md) before accepting real user data.

The production inventory pins an [Ohio AMI candidate](tofu/README.md#initial-ohio-candidate). Before provisioning, run `lucidity infra ami-discover production` with authorized AWS access and check the ID, availability, publisher, epoch and boot mode against the saved compute plan. Confirm the production environment protections, credentials, DNS and provider accounts before opening traffic.

## Repository map

| Path | Responsibility |
| --- | --- |
| [modules](modules) | Den aspects, flake exports, checks and locked inputs |
| [nix/modules](nix/modules) | Shared NixOS configuration, EC2 and local VM differences |
| [deployments](deployments) | Environment inventories and immutable image references |
| [nix/infra](nix/infra) and [tofu](tofu) | Terranix entry points, provider locks and OpenTofu modules |
| [scripts](scripts) and [tests](tests) | Operator CLI, runtime helpers, qualification and regression tests |
| [workflows](.github/workflows) | Validation, builds, dependency proposals, infrastructure and approvals |

Use `nix run .#write-flake` after editing flake-file declarations, then review `flake.nix` and `flake.lock`. Run `nix fmt` before submitting. Production uses Nebula. The optional [NetBird runtime](docs/reference/netbird-runtime.md) and [dashboard package](docs/reference/netbird-dashboard.md) remain separate from both host configurations. Grafana, Loki, Alloy and OpenBao are optional and disabled by default.
