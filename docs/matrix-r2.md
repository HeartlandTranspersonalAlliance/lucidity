# Matrix media storage review

**Keep media on the existing encrypted data volume.** The [R2 module](../tofu/modules/matrix-r2/main.tf)
has no caller in either production infrastructure root. Its default input is
null. Merging this preparation creates no bucket, account permissions, public
endpoint, mount or data transfer. No Cloudflare subscription is needed to test it.

Run `nix run .#lucidity -- infra check` from the checkout. The
[mock plans](../nix/infra/tests/matrix-r2.tftest.hcl) use the locked provider
and a synthetic account. Only the explicit fixture plans a Standard bucket
with the Eastern North America [location hint](https://developers.cloudflare.com/r2/reference/data-location/).
The hint offers no residency guarantee. The module disables the managed
`r2.dev` domain, sets no custom domain, forbids forced emptying and protects
the resources against planned destruction while their configuration is present.

## When to revisit storage

Measure growth between backups. On the host, use the active Matrix path in
the backup contract. The following read-only checks report aggregate sizes
without listing media files. Run them outside the backup window.

```bash
set -euo pipefail
mountpoint -q /srv/lucidity
contract=/etc/lucidity/backup.json
matrix=$(jq -er '[.sources[] | select(.unit == "continuwuity.service") | .statePath] |
    select(length == 1) | .[0]' "$contract")
df -B1 --output=size,avail,pcent /srv/lucidity
sudo du -xs -B1 -- "$matrix/media"
jq -er '.sources[].statePath' "$contract" | while IFS= read -r path; do
    sudo du -xs -B1 --dereference-args -- "$path"
done
```

The media directory is already included in the Matrix total. Count it once.
Estimate peak free space by subtracting a full second copy of **all** backup
sources from available bytes. Allow extra room for growth, metadata and any
enabled PostgreSQL dump. [Backup staging](../scripts/backup.sh) happens on
the same volume and cannot assume space savings from reflinks.

Start a capacity review if projected staging would leave less than 20% free,
or sooner if growth or backup downtime warrants it. The existing
[`LowDisk` alert](../nix/modules/monitoring.nix) watches actual free space
for five minutes and can miss a short staging peak. Check which workload is
growing. Compare local expansion with [R2 storage and request costs](https://developers.cloudflare.com/r2/pricing/),
origin transfer and independent backup costs. No threshold triggers a migration.

## Before a future cutover

1. **Review the storage adapter.** [Continuwuity documents filesystem media storage](https://continuwuity.org/maintenance.html).
   Recheck native S3 support in the deployed version. If considering a mount,
   rehearse file creation, renames, deletion, thumbnail generation, recovery
   after a disconnect and restart with synthetic data. Keep RocksDB and
   signing material local. Block startup and backups on a missing mount to
   prevent silent writes to a second copy.
2. **Review provisioning separately.** Confirm the owning Cloudflare account,
   billing, location and absence of an existing bucket with the proposed name.
   Use isolated protected state and separate operator permissions. Keep DNS
   tokens unchanged. Give a future runtime adapter only the [bucket-scoped
   object permissions](https://developers.cloudflare.com/r2/api/tokens/) it needs.
   Keep credentials out of Git, plans, Nix and logs.
3. **Verify privacy before writes.** Check the managed domain is disabled and
   the custom domain list is empty in Cloudflare. The [locked provider's
   managed-domain Read method](https://github.com/cloudflare/terraform-provider-cloudflare/blob/v5.30.0/internal/services/r2_managed_domain/resource.go#L139-L145)
   skips refresh. A clean plan cannot establish privacy. Preserve authenticated
   Matrix downloads and federation. Keep the existing cache restrictions on
   Matrix, signed OpenPost files and expiring OOYE pictures. Test anonymous
   denial and authorized access with disposable media.
4. **Prove recovery.** The current [recovery procedures](recovery.md) cover the
   local volume. AWS volume snapshots cannot restore R2 objects. Rehearse an
   independent backup of the objects paired with a consistent Matrix database
   snapshot. Restore into isolation and compare object counts, sizes and hashes
   against a manifest. Test old media references, thumbnails and new uploads.
5. **Plan a reversible switch.** Obtain separate approval for the copy and
   cutover. Quiesce writers for the final sync, verify the manifest and retain
   the original tree. Before reopening writes, prove rollback with the matching
   database. After reopening, reconcile new uploads and deletions before
   reverting. Retire the local copy only after a verified restore and explicit
   review.
