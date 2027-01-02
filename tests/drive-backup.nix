{
  lib,
  pkgs,
  host,
  test,
  infra,
}: let
  inherit (host.config.lucidity) deployment;
  secret = "lucidity/production/drive-backup";
  base = removeAttrs deployment ["drive_backup_enabled"];
  fixture = overrides:
    (host.extendModules {
      modules = [{lucidity.deployment = lib.mkForce (base // overrides);}];
    }).config;
  disabled = fixture {};
  enabled = fixture {drive_backup_enabled = true;};
  inventory = cfg:
    lib.unique (
      (map (item: item.secretId) (lib.attrValues cfg.lucidity.appSecrets))
      ++ (cfg.lucidity.deployment.reserved_secrets or [])
    );
  timer = enabled.systemd.timers.lucidity-drive-backup;
  unit = enabled.systemd.services.lucidity-drive-backup;
  service = unit.serviceConfig;
  contract = cfg: builtins.fromJSON cfg.environment.etc."lucidity/backup.json".text;
  rules = cfg: builtins.head cfg.services.prometheus.rules;
  inactive = cfg:
    !(cfg.systemd.services ? lucidity-drive-backup)
    && !(cfg.systemd.timers ? lucidity-drive-backup)
    && !(contract cfg ? drive_backup_enabled)
    && !(lib.hasInfix "lucidity_drive_backup_timestamp" (rules cfg));
in
  assert inactive disabled && inactive test;
  assert (deployment.drive_backup_enabled or false) || inactive host.config;
  assert (contract enabled) == (contract disabled) // {drive_backup_enabled = true;};
  assert enabled.lucidity.appSecrets == disabled.lucidity.appSecrets;
  assert inventory enabled == inventory disabled && !(lib.elem secret (inventory enabled));
  assert service.LoadCredentialEncrypted == ["lucidity-drive:/etc/credstore.encrypted/lucidity-drive"];
  assert lib.elem "timers.target" timer.wantedBy;
  assert timer.timerConfig.OnCalendar == "*-*-* 04:15:00 UTC" && timer.timerConfig.Persistent;
  assert lib.elem "lucidity-backup.service" unit.after && !(lib.elem "lucidity-backup.service" unit.wants);
  assert service.UMask == "0077" && service.RuntimeDirectoryMode == "0700";
  assert service.NoNewPrivileges && service.ProtectSystem == "strict" && service.InaccessiblePaths == ["/srv/lucidity"];
  assert lib.hasSuffix "/bin/lucidity-drive-backup run" service.ExecStart;
  assert lib.hasInfix "absent(lucidity_drive_backup_timestamp)" (rules enabled);
    pkgs.runCommand "lucidity-drive-backup-check" {
      nativeBuildInputs = [pkgs.jq pkgs.prometheus.cli];
    } ''
      test -x ${lib.removeSuffix " run" service.ExecStart}
      jq -e --argjson expected '${builtins.toJSON (inventory enabled)}' \
        '(.module.deployment.runtime_secrets | sort) == ($expected | sort)' ${infra}
      promtool check rules ${pkgs.writeText "drive-rules.json" (rules enabled)}
      touch "$out"
    ''
