{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) types mkOption;
  cfg = config.lucidity;
  secret = types.submodule {
    options = {
      secretId = mkOption {type = types.strMatching "lucidity/(test|production)/[a-z0-9-]+";};
      key = mkOption {type = types.strMatching "[a-zA-Z0-9_-]+";};
      owner = mkOption {
        type = types.str;
        default = "root";
      };
      group = mkOption {
        type = types.str;
        default = "root";
      };
      mode = mkOption {
        type = types.enum ["0400" "0440" "0444"];
        default = "0400";
      };
    };
  };
  prod = cfg.environment == "production";
  provider = pkgs.callPackage ../pkgs/aws-workload-credentials-provider.nix {};
  python = pkgs.python3.withPackages (p: [p.bcrypt]);
  metadata = pkgs.writeText "lucidity-credential-contract.json" (builtins.toJSON cfg.appSecrets);
  command = pkgs.writeShellScript "lucidity-materialize" ''
    exec ${python}/bin/python3 ${../../scripts/credentials.py} ${cfg.environment} ${metadata}
  '';
in {
  options.lucidity.appSecrets = mkOption {
    type = types.attrsOf secret;
    default = {};
  };
  config = {
    assertions =
      lib.mapAttrsToList (name: v: {
        assertion =
          builtins.match "[a-z][a-z0-9-]+" name
          != null
          && name != "ntfy-publisher"
          && lib.hasPrefix "lucidity/${cfg.environment}/" v.secretId
          && (v.mode != "0444" || name == "admin-key");
        message = "Invalid or cross-environment secret reference: ${name}";
      })
      cfg.appSecrets;
    systemd.services.lucidity-provider-token = lib.mkIf prod {
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = "lucidity-provider";
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
      };
      script = ''
        ${pkgs.openssl}/bin/openssl rand -hex 32 > /run/lucidity-provider/token
      '';
    };
    systemd.services.lucidity-provider = lib.mkIf prod {
      requires = ["lucidity-provider-token.service"];
      after = ["network-online.target" "lucidity-provider-token.service"];
      wants = ["network-online.target"];
      environment = {
        AWS_REGION = cfg.deployment.region;
        AWS_TOKEN = "file://%d/token";
      };
      serviceConfig = {
        ExecStart = "${lib.getExe provider} sm start";
        LoadCredential = "token:/run/lucidity-provider/token";
        DynamicUser = true;
        StateDirectory = "lucidity-provider";
        WorkingDirectory = "/var/lib/lucidity-provider";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        Restart = "on-failure";
        RestartSec = 5;
        LimitCORE = 0;
      };
    };
    systemd.services.lucidity-secrets = {
      description = "Resolve scoped runtime files in tmpfs";
      wantedBy = ["multi-user.target"];
      requires = lib.optional prod "lucidity-provider.service";
      after = ["network-online.target"] ++ lib.optional prod "lucidity-provider.service";
      wants = ["network-online.target"];
      path = lib.optional prod pkgs.asm-exec;
      environment.AWS_REGION = cfg.deployment.region;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = command;
        RuntimeDirectory = "lucidity/secrets";
        RuntimeDirectoryMode = "0711";
        UMask = "0077";
        ProtectSystem = "strict";
        ReadWritePaths = ["/var/lib/lucidity"];
        ProtectHome = true;
        PrivateTmp = true;
        LimitCORE = 0;
        TimeoutStartSec = "5min";
        NoNewPrivileges = true;
      };
    };
  };
}
