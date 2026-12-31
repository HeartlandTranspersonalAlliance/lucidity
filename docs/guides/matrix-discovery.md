# Matrix discovery at heartlandta.org

GitHub Pages publishes the two extensionless files from `hta-site/public/.well-known/matrix/`.
Pages ignores `_headers`. The [single Cloudflare rule](../../deployments/cloudflare/matrix-discovery-rule.json)
sets only `Content-Type` to `application/json`. It preserves the origin's wildcard CORS header.
It covers the exact paths `/.well-known/matrix/client` and `/.well-known/matrix/server`
on `heartlandta.org` for GET or HEAD responses with status 200.

## Before any change

1. From the Lucidity checkout run `python3 -I scripts/verify_matrix_discovery.py`.
   If it passes, stop. If only the MIME checks fail, run the same command with
   `--baseline`. That permits GitHub Pages' `application/octet-stream` while
   still requiring HTTPS, direct 200 responses, the expected JSON, one wildcard
   CORS header and the Heartland HTML homepage. Resolve any other failure first.
2. Check authoritative apex A and AAAA answers and confirm proxy status in
   Cloudflare. DNS-only traffic goes straight to Pages, bypassing all transforms.
   **Obtain explicit site-owner approval for proxying the whole apex** before
   changing DNS. This affects every page, asset, form and existing edge policy.
   If approval is missing, leave DNS and rules unchanged.
3. Record the original apex record IDs, addresses, TTLs and proxy flags, plus
   the HTTPS homepage, `www` redirect and an unrelated 404 response. Confirm
   GitHub Pages still owns the custom domain, enforces HTTPS and serves a valid
   origin certificate covering `heartlandta.org`. Confirm the renewal and
   domain-validation process will work through the proxy. Require an active
   Cloudflare edge certificate, Full (strict) origin TLS and review of existing
   redirects, Workers, WAF and caching for the apex. Stop on any uncertainty.

## Apply one rule in an approved window

1. Have the zone owner inspect the `http_response_headers_transform` zone
   entry point. Save its ID, version, ordered rules and IDs. Check capacity
   and expression support on this plan. Stop if a rule conflicts or a shared
   infrastructure owner would overwrite the change. If the same
   `lucidity_matrix_discovery_json` rule exists, verify its definition and
   reuse it. Never duplicate it or change an unfamiliar rule.
2. If needed, have the owner enable proxying on the existing apex A and AAAA
   records under the separate approval. Preserve record values, `www`, mail
   and all other DNS. After DNS propagation, confirm Cloudflare is serving
   the apex, rerun the baseline and compare the site checks above.
3. [Append the JSON object as one rule](https://developers.cloudflare.com/ruleset-engine/rulesets-api/add-rule/)
   using `POST /zones/{zone_id}/rulesets/{ruleset_id}/rules`. If the phase is
   confirmed absent, the owner can [create the entry point](https://developers.cloudflare.com/ruleset-engine/rulesets-api/create/)
   with kind `zone`, the phase above and this object as the sole member of
   `rules`. A failed read cannot establish absence. Never replace a ruleset,
   import the shared phase into Lucidity or grant transform access to its
   DNS automation. Record the new rule ID. Re-read and compare all pre-existing
   rules and their order against the saved version.

## Verify or roll back

Run `python3 -I scripts/verify_matrix_discovery.py` **without** `--baseline`
from an external network. Both documents must pass with `application/json`
and the homepage must remain HTML. Compare `www` and the unrelated 404.
Check the delegated `matrix.heartlandta.org` DNS, TLS, `/_matrix/client/versions`
and `/_matrix/federation/v1/version` separately before issuing accounts.

On failure, match the recorded rule ID, reference and definition. Remove only
the rule created in this change with
`DELETE /zones/{zone_id}/rulesets/{ruleset_id}/rules/{rule_id}`. Leave the
entry point and other rules intact. If the proxy cutover caused a regression,
have the owner restore the recorded apex proxy flags and TTLs under the
approved rollback plan. Check DNS propagation, rerun `--baseline` and compare
site behavior. Stop and consult the owner if any recorded object has drifted.
