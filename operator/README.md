# Migrating application credentials to OpenBao

**Staged only.** Production still reads its current AWS references and the Drive job uses its host credential. The migration package contains metadata only. Building or testing it cannot register a production service, initialize a real vault, grant access, edit a GitHub environment or withdraw IAM.

## Build and verify

From the repository root on Linux, use the pinned toolchain and an isolated Nix sandbox.

```sh
nix build --no-link --print-out-paths .#bao-contract
nix build --no-link .#checks.x86_64-linux.bao-contract \
  .#checks.x86_64-linux.openbao .#checks.x86_64-linux.openbao-vm
```

The [declaration](secretspec.toml) defines seven consumers for twelve fields. The package renders the current file metadata and the exact target paths in `mapping.json`, one read-only HCL policy per consumer and a separate snapshot policy. The Matrix server and Dex share only their OIDC client secret. A change in the runtime inventory must reconcile with the declaration. The tests exercise the generated policies against an isolated KV v2 mount, deny unrelated reads, writes and snapshot downloads and use only synthetic inputs.

For an independent [recovery rehearsal](../tests/bao/README.md) on a workstation with [devenv 2.5](https://devenv.sh/integrations/secretspec/), SecretSpec and OpenBao installed, run `bash tests/bao/run.sh`. The integration uses the standalone [SecretSpec OpenBao provider](https://secretspec.dev/providers/openbao/). Keep secret resolution at runtime. Never interpolate values into Nix, generated units, command arguments or shell startup. Treat output filtering as a convenience. It does not cover every shell or logging path.

## Cutover order

1. Keep the AWS instance role for AWS operations such as backup bucket access, signed release retrieval, managed host operations and any required key operations. Retain separate recovery access to the admin public key, Nebula identity, Restic recovery credentials, Drive grant and host access. Restoring the vault must not require first opening that same vault. The application inventory deliberately excludes these bootstrap dependencies.
2. Review a supported non-HSM package, disk and memory headroom, service qualification and the live [seal](https://openbao.org/docs/concepts/seal/) design before enablement. The pinned test build warns about the retirement of its HSM distribution. The existing single-commit OOYE qualification exception does not authorize OpenBao. The inventory switch remains off. A single node has no failover.
3. Run the node in a dedicated systemd network namespace with [Raft storage](https://openbao.org/docs/configuration/storage/raft/) in its own persistent directory. Only specifically authorized units that join the namespace may reach that loopback. Keep the listener off the normal host, public and container networks. Add an independently protected audit destination and test audit failures. Complete initialization privately and separate the original unseal shares from backups. Protect and retire the initialization token after setting up limited operator identities. Confirm a reboot can be recovered with the intended operators available.
4. Before making production credentials depend on the node, use the separate snapshot-only role for [Raft snapshots](https://openbao.org/docs/commands/operator/raft/). Write to a different encrypted repository from the daily application copies. Keep unseal shares and the repository recovery material outside it. Verify an off-host restore onto a clean, isolated node, unseal with original shares, check service policies and inspect or revoke restored token leases before restoring connectivity. Rehearse losing both the VM and the primary cloud. Do not copy the live Raft directory as an application backup.
5. Pilot a single low-impact consumer in parallel. Use the existing scoped AWS resolver as the source. Seed only the mapped field at the declared KV v2 path with the key `value`. Preserve every byte, especially encryption keys and appservice registrations. Require an empty destination or a matching prior version. Verify equivalence privately without outputting data or hashes. Keep runtime tokens in private credential files. Each short-lived materializer must use its own read policy, `BAO_TOKEN_PATH`, the production profile and a single scope. Render only the mapped files to private temporary memory with existing permissions. Discard the token and environment before starting the consumer.
6. Test fallback to the original source, renewals, rollback, reboot and independent recovery. Switch one workload at a time. Require explicit review of each permission reduction. Retain existing AWS secret containers through the rollback window. Do not delete, replace or rotate existing keys as a side effect of moving providers.
7. GitHub-hosted runners cannot reach this private listener. Continue using existing GitHub OIDC for AWS. If a workflow later needs a provider-neutral secret, review a dedicated broker or a one-way publication process for that single field with separate rotation and revocation. Keep root, unseal and reusable vault credentials out of GitHub. Only non-sensitive settings belong in Actions variables.
