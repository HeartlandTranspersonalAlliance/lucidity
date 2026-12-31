{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.lucidity;
  active = lib.filterAttrs (_: a: a.enable) cfg.apps;
  images = lib.mapAttrs (_: a: a.image) (lib.filterAttrs (_: a: a.image != null) active);
in {
  options.lucidity = {
    environment = lib.mkOption {type = lib.types.enum ["production" "test"];};
    deployment = lib.mkOption {type = lib.types.attrs;};
  };
  config = {
    assertions = [
      {
        assertion = cfg.deployment.environment == cfg.environment && cfg.deployment.schema_version == 2;
        message = "Select the correct Lucidity v2 environment inventory.";
      }
      {
        assertion = cfg.environment == "production" || cfg.deployment.data_policy == "synthetic-only";
        message = "The local VM must use only synthetic data.";
      }
    ];
    system.stateVersion = "26.05";
    networking.hostName =
      if cfg.environment == "production"
      then "lucidity"
      else "lucidity-test";
    time.timeZone = "UTC";
    lucidity = {
      foundation.enable = true;
      tools.enable = true;
      secretspec.enable = true;
      quadlet.enable = true;
      apps.ooye.enable = lib.mkDefault (cfg.deployment.ooye_enabled or false);
    };
    virtualisation.podman = {
      enable = true;
      dockerCompat = false;
      defaultNetwork.settings.dns_enabled = true;
    };
    virtualisation.docker.enable = false;
    system.autoUpgrade.enable = false;
    nix.settings = {
      trusted-users = ["root"];
      extra-substituters = ["https://lucidity.cachix.org"];
      extra-trusted-public-keys = ["lucidity.cachix.org-1:EiVuaCjci+zOjSGxHE3nOXVNPVCfXfwfCFzba1vnirA="];
      max-jobs = 0;
      require-sigs = true;
    };
    environment.systemPackages = with pkgs; [lucidity curl jq git nebula awscli2 restic btop];
    environment.etc = {
      "lucidity/images.json".text = builtins.toJSON images;
      "lucidity/apps.json".text = builtins.toJSON (lib.mapAttrs (_: a: {
          inherit (a) kind hostname unit statePath backup image;
        })
        active);
      "lucidity/health" = {
        mode = "0555";
        source = pkgs.writeShellScript "lucidity-health" ''
          set -eu
          export PATH=/run/current-system/sw/bin
          systemctl is-active --quiet nginx.service
          systemctl is-active --quiet prometheus.service
          systemctl is-active --quiet ntfy-sh.service
          ${lib.optionalString (cfg.environment == "production") ''
            mountpoint -q /srv/lucidity
            systemctl is-active --quiet nebula@mesh.service
          ''}
          exec lucidity-app-health
        '';
      };
    };
    systemd.tmpfiles.rules = [
      "d /srv/lucidity 0755 root root -"
      "d /var/lib/lucidity 0700 root root -"
    ];
    services.journald.storage = "persistent";
    zramSwap = {
      enable = true;
      memoryPercent = 25;
    };
  };
}
