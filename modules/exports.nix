{den, ...}: {
  flake.nixosModules = {
    lucidity = den.lib.aspects.resolve "nixos" den.aspects.lucidity-foundation;
    lucidity-tools = den.lib.aspects.resolve "nixos" den.aspects.lucidity-tools;
    lucidity-quadlet = den.lib.aspects.resolve "nixos" den.aspects.lucidity-quadlet;
    lucidity-secretspec = den.lib.aspects.resolve "nixos" den.aspects.lucidity-secretspec;
  };
}
