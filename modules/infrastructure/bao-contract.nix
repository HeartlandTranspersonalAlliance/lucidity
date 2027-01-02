# Render offline metadata only. Never resolve credentials during evaluation.
{
  config,
  lib,
  ...
}: let
  apps = config.flake.nixosConfigurations.lucidity.config.lucidity.appSecrets;
  spec = builtins.fromTOML (builtins.readFile ../../operator/secretspec.toml);
  bootstrap = ["admin-key" "nebula-ca" "nebula-host" "nebula-key" "restic"];
  runtime = removeAttrs apps bootstrap;
  toKey = file: lib.toUpper (builtins.replaceStrings ["-"] ["_"] file);
  names = lib.attrNames spec.profiles.production;
  scopeNames = lib.mapAttrs (_: scope: scope.secrets) spec.scopes;
  path = name: "secret/data/secretspec/lucidity/production/${name}";
  policy = scope:
    lib.concatMapStrings (name: ''
      path "${path name}" {
        capabilities = ["read"]
      }
    '')
    scope;
  entries =
    lib.mapAttrs (file: ref: {
      inherit file;
      inherit (ref) owner group mode;
      field = toKey file;
      target = path (toKey file);
      source = {
        inherit (ref) secretId key;
      };
    })
    runtime;
in {
  perSystem = {pkgs, ...}: let
    bundle = assert spec.project.name == "lucidity";
    assert names == lib.sort builtins.lessThan (map toKey (lib.attrNames runtime));
    assert names == lib.sort builtins.lessThan (lib.unique (lib.flatten (lib.attrValues scopeNames)));
    assert lib.all (name: builtins.match "[A-Z][A-Z0-9_]*" name != null) names;
    assert lib.all (xs: xs != [] && lib.length xs == lib.length (lib.unique xs)) (lib.attrValues scopeNames);
      pkgs.linkFarm "lucidity-openbao-contract" ([
          {
            name = "secretspec.toml";
            path = ../../operator/secretspec.toml;
          }
          {
            name = "mapping.json";
            path = pkgs.writeText "lucidity-paths.json" (builtins.toJSON entries);
          }
          {
            name = "policies/snapshot.hcl";
            path = pkgs.writeText "snapshot.hcl" ''
              path "sys/storage/raft/snapshot" { capabilities = ["read"] }
            '';
          }
        ]
        ++ lib.mapAttrsToList (name: scope: {
          name = "policies/${name}.hcl";
          path = pkgs.writeText "${name}.hcl" (policy scope);
        })
        scopeNames);
  in {
    packages.bao-contract = bundle;
    checks.bao-contract =
      pkgs.runCommand "lucidity-openbao-contract-check" {
        nativeBuildInputs = [pkgs.python3 pkgs.secretspec pkgs.openbao];
      } ''
        python3 -I -B ${../../tests/bao-contract.py} ${bundle} ${../../tests/bao/verify.py}
        touch "$out"
      '';
  };
}
