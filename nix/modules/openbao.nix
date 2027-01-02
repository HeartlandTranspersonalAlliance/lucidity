{
  config,
  lib,
  pkgs,
  ...
}: let
  # This inventory field participates in release qualification. Never use a
  # second switch that could activate the daemon outside that check.
  enabled = config.lucidity.deployment.openbao or false;
  settings = {
    ui = false;
    raw_storage_endpoint = false;
    api_addr = "http://127.0.0.1:8200";
    cluster_addr = "https://127.0.0.1:8201";
    listener.tcp = {
      type = "tcp";
      address = "127.0.0.1:8200";
      cluster_address = "127.0.0.1:8201";
      # These endpoints exist only inside the daemon's network namespace.
      tls_disable = true;
    };
    storage.raft = {
      path = "/var/lib/openbao/raft";
      node_id = "lucidity-1";
    };
  };
in {
  assertions = [
    {
      assertion = config.services.openbao.enable == enabled;
      message = "OpenBao must follow the release-qualified Lucidity inventory.";
    }
    {
      assertion =
        !enabled
        || (config.services.openbao.settings
          == settings
          && config.services.openbao.extraArgs == []
          && config.systemd.services.openbao.serviceConfig.PrivateNetwork);
      message = "Review changes to OpenBao isolation, storage or seal configuration before activation.";
    }
  ];

  services.openbao = lib.mkIf enabled {
    enable = true;
    inherit settings;
  };

  # Only explicitly joined local units can reach this private loopback.
  # No initializer, unseal material or application token belongs in Nix.
  systemd.services.openbao = lib.mkIf enabled {
    serviceConfig = {
      ExecStartPre = "${pkgs.coreutils}/bin/install -d -m 0700 ${settings.storage.raft.path}";
      PrivateNetwork = true;
      IPAddressDeny = "any";
      IPAddressAllow = ["127.0.0.1/32"];
      PrivateDevices = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      InaccessiblePaths = ["-/run/lucidity" "-/run/lucidity-provider" "-/var/lib/lucidity" "-/srv/lucidity"];
    };
  };
}
