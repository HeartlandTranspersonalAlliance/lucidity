{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.lucidity;
  enabled = cfg.environment == "production" && (cfg.deployment.drive_backup_enabled or false);
  command = pkgs.writeShellApplication {
    name = "lucidity-drive-backup";
    runtimeInputs = [pkgs.restic pkgs.rclone pkgs.systemd];
    inheritPath = false;
    text = ''
      exec ${pkgs.python3}/bin/python3 -I -B ${../../scripts/backup_drive.py} "$@"
    '';
  };
in {
  config = lib.mkIf enabled {
    # Resolve the host credential only for the backup job.
    environment.systemPackages = [command];
    systemd.services.lucidity-drive-backup = {
      description = "Verify an independent encrypted copy of the daily application backup";
      after = ["network-online.target" "lucidity-secrets.service" "lucidity-backup.service"];
      wants = ["network-online.target" "lucidity-secrets.service"];
      serviceConfig = {
        Type = "oneshot";
        LoadCredentialEncrypted = ["lucidity-drive:/etc/credstore.encrypted/lucidity-drive"];
        ExecStart = "${lib.getExe command} run";
        TimeoutStartSec = "4h";
        UMask = "0077";
        Nice = 15;
        IOSchedulingClass = "idle";
        RuntimeDirectory = "lucidity-drive-backup";
        RuntimeDirectoryMode = "0700";
        ProtectSystem = "strict";
        ReadWritePaths = ["/run/lock" "/var/lib/lucidity"];
        InaccessiblePaths = ["/srv/lucidity"];
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        LimitCORE = 0;
      };
    };
    systemd.timers.lucidity-drive-backup = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "*-*-* 04:15:00 UTC";
        Persistent = true;
      };
    };
  };
}
