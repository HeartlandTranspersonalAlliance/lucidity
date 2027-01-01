{
  config,
  lib,
  ...
}: let
  production = config.flake.nixosConfigurations.lucidity.config;
  test = config.flake.nixosConfigurations.lucidity-test.config;
  localModule = config.flake.nixosModules.lucidity-local;
in {
  perSystem = {pkgs, ...}: {
    checks = {
      applications = import ../../tests/apps.nix {inherit pkgs lib production test;};
      platform-vm = import ../../tests/platform-vm.nix {inherit pkgs localModule;};
      platform = assert production.services.amazon-ssm-agent.enable;
      assert lib.elem "veth*" production.networking.dhcpcd.denyInterfaces;
      assert production.networking.firewall.allowedTCPPorts == [];
      assert production.services.openssh.settings.PermitRootLogin == "no";
      assert production.services.nebula.networks.mesh.isLighthouse;
      assert lib.elem "lucidity-secrets.service" production.systemd.services."nebula@mesh".requires;
      assert lib.elem "lucidity-provider.service" production.systemd.services.lucidity-secrets.requires;
      assert production.fileSystems."/srv/lucidity".device == "/dev/disk/by-label/LUCIDITY_DATA";
      assert production.virtualisation.podman.enable && !production.virtualisation.docker.enable;
      assert test.virtualisation.cores == 2 && test.virtualisation.memorySize == 4096;
      assert !(test.systemd.services ? lucidity-gitops);
      assert !production.services.grafana.enable
      && !production.services.loki.enable
      || (production.lucidity.deployment.extended_monitoring or false);
        pkgs.runCommand "lucidity-contracts" {
          nativeBuildInputs = [pkgs.git pkgs.bash (pkgs.python3.withPackages (p: [p.bcrypt])) pkgs.jq pkgs.shellcheck pkgs.actionlint];
          src = lib.fileset.toSource {
            root = ../..;
            fileset = lib.fileset.unions [../../scripts ../../tests ../../.github ../../deployments];
          };
        } ''
          cd "$src"
          python3 -B -m unittest discover -s tests -p 'test_*.py'
          bash tests/test-ci-notify.sh
          bash tests/test-qualified.sh
          shellcheck scripts/*.sh
          actionlint -shellcheck="" .github/workflows/*.yml
          touch "$out"
        '';
    };
  };
}
