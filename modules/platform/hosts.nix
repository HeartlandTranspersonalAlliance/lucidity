{
  config,
  inputs,
  den,
  lib,
  ...
}: let
  pkgsFor = final: _: {
    ooye = final.callPackage ../../nix/pkgs/ooye.nix {ooyeSrc = inputs.ooye;};
    asm-exec = final.callPackage ../../nix/pkgs/asm-exec.nix {};
    lucidity = final.callPackage ../../nix/pkgs/lucidity.nix {};
  };
  host = env: {
    imports = [
      config.flake.nixosModules.lucidity
      inputs.determinate.nixosModules.default
      ../../nix/modules/platform.nix
      ../../nix/modules/secrets.nix
      ../../nix/modules/network.nix
      ../../nix/modules/apps.nix
      ../../nix/modules/monitoring.nix
      ../../nix/modules/backup.nix
    ];
    nixpkgs.overlays = [pkgsFor];
    lucidity = {
      environment = env;
      deployment = builtins.fromJSON (builtins.readFile (../../deployments + "/${env}.json"));
    };
  };
  system = "x86_64-linux";
in {
  imports = [inputs.den.flakeModules.default inputs.treefmt-nix.flakeModule ../../nix/flake/formatting.nix];
  den.systems = [system];
  systems = [system];
  den.aspects.lucidity-host.nixos = host "production";
  den.aspects.lucidity-local.nixos = host "test";
  flake.nixosModules.lucidity-local = den.lib.aspects.resolve "nixos" den.aspects.lucidity-local;
  flake.nixosConfigurations = {
    lucidity = inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        (den.lib.aspects.resolve "nixos" den.aspects.lucidity-host)
        ../../nix/modules/ec2.nix
        ../../nix/modules/gitops.nix
      ];
    };
    lucidity-test = inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        config.flake.nixosModules.lucidity-local
        ../../nix/modules/local.nix
        (inputs.nixpkgs + "/nixos/modules/virtualisation/qemu-vm.nix")
      ];
    };
  };
  perSystem = {pkgs, ...}: let
    cli = pkgs.callPackage ../../nix/pkgs/lucidity.nix {};
  in {
    packages.lucidity = cli;
    packages.default = cli;
    apps.lucidity = {
      type = "app";
      program = lib.getExe cli;
      meta.description = "Lucidity operator commands";
    };
    devShells.default = pkgs.mkShell {
      packages = with pkgs; [cli jq alejandra deadnix shellcheck actionlint opentofu awscli2 gh nebula secretspec (python3.withPackages (p: [p.bcrypt]))];
    };
  };
}
