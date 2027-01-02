{
  config,
  lib,
  ...
}: let
  cfg = config.lucidity;
  prod = cfg.environment == "production";
  drive = prod && (cfg.deployment.drive_backup_enabled or false);
  units = lib.filterAttrs (_: a: a.enable && a.backup) cfg.apps;
  # Stop the Discord bridge before Matrix, then restart in reverse order.
  names = lib.attrNames units;
  order = lib.optional (units ? ooye) "ooye" ++ lib.remove "ooye" names;
in {
  imports = [./drive-backup.nix];
  lucidity.appSecrets.restic = {
    secretId = "lucidity/${cfg.environment}/restic";
    key = "password";
  };
  environment.etc."lucidity/backup.json".text = builtins.toJSON ({
      environment = cfg.environment;
      sources =
        map (name: {inherit (units.${name}) unit statePath;}) order
        # Copy the broker after the homeserver. The reverse restart order
        # makes discovery available before Matrix starts again.
        ++ lib.optional (prod && (cfg.deployment.matrix_sso_enabled or false)) {
          unit = "lucidity-matrix-sso.service";
          statePath = "/srv/lucidity/matrix-sso";
        }
        ++ [
          {
            unit = "ntfy-sh.service";
            statePath = "/var/lib/ntfy-sh";
          }
        ];
      postgres = lib.any (a: a.enable && a.database) (lib.attrValues cfg.apps);
    }
    // lib.optionalAttrs drive {drive_backup_enabled = true;});
  systemd.services.lucidity-backup = {
    requires = ["lucidity-secrets.service"];
    after = ["network-online.target" "lucidity-secrets.service"];
    wants = ["network-online.target"];
    unitConfig.RequiresMountsFor = "/srv/lucidity";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "/run/current-system/sw/bin/lucidity backup run";
      UMask = "0077";
      Nice = 15;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "2h";
    };
  };
  systemd.timers.lucidity-backup = lib.mkIf prod {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = "*-*-* 02:00:00 UTC";
      Persistent = true;
    };
  };
}
