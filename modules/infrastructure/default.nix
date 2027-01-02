{
  inputs,
  config,
  lib,
  ...
}: let
  host = config.flake.nixosConfigurations.lucidity.config.lucidity;
  # Keep Matrix and OpenPost DNS stable during private enrollment. Other
  # mesh-only names (notably OOYE) need a TLS SAN, never a public A record.
  web = lib.filterAttrs (name: app:
    app.enable && app.hostname != null && (!app.meshOnly || lib.elem name ["continuwuity" "openpost"]))
  host.apps;
  # Pass identifiers only. No app configuration or secret payloads enter state.
  effectiveDNS = assert !(web ? mesh); (lib.mapAttrs (_: app: app.hostname) web) // {inherit (host.deployment.dns) mesh;};
  runtimeSecrets = lib.unique (
    (map (credential: credential.secretId) (lib.attrValues host.appSecrets))
    ++ (host.deployment.reserved_secrets or [])
  );
in {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    stack = module: extraArgs:
      inputs.terranix.lib.terranixConfiguration {
        inherit system extraArgs;
        modules = [module];
      };
    infra = stack ../../nix/infra/aws.nix {inherit effectiveDNS runtimeSecrets;};
    state = stack ../../nix/infra/state.nix {};
  in {
    packages = {inherit infra state;};
    checks.infrastructure =
      pkgs.runCommand "lucidity-infrastructure" {
        nativeBuildInputs = [pkgs.jq pkgs.opentofu pkgs.shellcheck];
      } ''
        jq -e '.module.deployment.source == "./modules/deployment" and .terraform.backend.s3 == {}' ${infra}
        jq -e '.module.deployment.dns | (has("ooye") | not) and (to_entries | all(.value != "${host.deployment.dns.bridge}"))' ${infra}
        ${lib.optionalString (host.deployment.matrix_sso_enabled or false) ''
          jq -e '.module.deployment.runtime_secrets | map(select(. == "lucidity/production/matrix-sso")) | length == 1' ${infra}
        ''}
        ${lib.optionalString (host.deployment.dns ? dashboard) ''
          jq -e '.module.deployment.dns.dashboard == "${host.deployment.dns.dashboard}"' ${infra}
        ''}
        jq -e '.module.bootstrap.source == "./modules/state-backend"' ${state}
        tofu fmt -check -recursive ${../../tofu}
        tofu fmt -check -recursive ${../../nix/infra/tests}
        shellcheck ${../../scripts/infra.sh}
        touch "$out"
      '';
  };
}
