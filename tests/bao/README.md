# Isolated OpenBao recovery drill

From the repository root, run `bash tests/bao/run.sh` as an ordinary Linux user with user namespaces enabled. The wrapper requires Bash, util-linux, iproute2, Python 3, OpenBao and SecretSpec on PATH. It creates a network namespace with only loopback. A sandbox that already provides this isolation can run `python3 -I -B tests/bao/verify.py` directly.

The optional first argument is a rendered NixOS server settings JSON file. The test checks it against the expected loopback configuration before choosing temporary ports and private scratch storage. The test accepts no deployment address or credentials. All keys, data, policies and tokens are disposable. Server output and child output are suppressed.

The fixture writes two generated values to [OpenBao KV v2 via SecretSpec’s default path layout](https://secretspec.dev/providers/openbao/#storage-model). It checks both the requested SecretSpec scope and an independently enforced read-only ACL. Each service receives only its own value. Neither service can access the other value, write its own path or download a Raft snapshot.

A third identity can save a [Raft snapshot](https://openbao.org/docs/commands/operator/raft/) but cannot read either KV path. After the original process exits, the test restores the saved snapshot to a fresh node with a different storage directory and verifies a two-share quorum from the original three shares. The same short-lived service tokens must still enforce the original policies and resolve the same values. Treat a real snapshot as sensitive and review restored token validity before exposing a recovered service.

The forced restore in the fixture handles the differently initialized disposable target. Production recovery requires independent custody of unseal material, protected off-host backups and an approved isolated restore. This exercise never exports a production snapshot or changes live authentication.
