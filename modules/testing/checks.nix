{
  config,
  lib,
  ...
}: let
  host = config.flake.nixosConfigurations.lucidity;
  production = host.config;
  withAccess = settings:
    (host.extendModules {
      modules = [
        {
          lucidity.deployment = lib.mkForce (production.lucidity.deployment
            // {
              openpost_public = true;
              openpost_access = settings;
            });
        }
      ];
    }).config;
  test = config.flake.nixosConfigurations.lucidity-test.config;
  hooks = system: (builtins.head system.services.prometheus.alertmanager.configuration.receivers).webhook_configs;
  alerts = production.services.prometheus.alertmanager.configuration;
  matrixEnabled = production.lucidity.deployment.matrix_alerts_enabled or false;
  productionSources = (builtins.fromJSON production.environment.etc."lucidity/backup.json".text).sources;
  ssoSource = {
    unit = "lucidity-matrix-sso.service";
    statePath = "/srv/lucidity/matrix-sso";
  };
  capacityReceiver =
    if matrixEnabled
    then "matrix-capacity"
    else "ntfy";
  localModule = config.flake.nixosModules.lucidity-local;
in {
  perSystem = {
    pkgs,
    self',
    ...
  }: {
    checks = {
      applications = import ../../tests/apps.nix {inherit pkgs lib production test withAccess;};
      drive-backup = import ../../tests/drive-backup.nix {
        inherit pkgs lib host test;
        inherit (self'.packages) infra;
      };
      dashboard = import ../../tests/dashboard.nix {inherit pkgs lib host test;};
      backup-capacity = assert production.systemd.timers.lucidity-backup-capacity.timerConfig.OnUnitActiveSec == "15min";
      assert !(test.systemd.timers ? lucidity-backup-capacity);
      assert !matrixEnabled || (lib.last alerts.receivers).webhook_configs == [(lib.last (hooks production))];
        pkgs.runCommand "lucidity-backup-capacity-check" {
          nativeBuildInputs = [pkgs.prometheus.cli production.services.prometheus.alertmanager.package];
        } ''
          cp ${pkgs.writeText "rules.json" (builtins.head production.services.prometheus.rules)} rules.json
          cp ${../../tests/backup-capacity.yml} test.yml
          promtool test rules test.yml
          config=${pkgs.writeText "routes.json" (builtins.toJSON alerts)}
          for name in BackupStagingLowDisk BackupProjectionUnavailable TestBackupStagingLowDisk; do
            amtool config routes test --config.file="$config" --verify.receivers=${capacityReceiver} alertname="$name"
          done
          amtool config routes test --config.file="$config" --verify.receivers=ntfy alertname=LowDisk
          touch "$out"
        '';
      inherit
        (import ../../tests/bao.nix {
          inherit pkgs lib host test;
          inherit (self'.packages) infra;
        })
        openbao
        openbao-vm
        ;
      matrix-login = import ../../tests/matrix-sso/check.nix {inherit lib pkgs host test;};
      platform-vm = import ../../tests/platform-vm.nix {inherit pkgs localModule;};
      platform = assert production.services.amazon-ssm-agent.enable;
      assert lib.elem ssoSource productionSources == (production.lucidity.deployment.matrix_sso_enabled or false);
      assert !(production.lucidity.deployment.matrix_sso_enabled or false)
      || lib.filter (unit: unit == "continuwuity.service" || unit == ssoSource.unit) (map (source: source.unit) productionSources) == ["continuwuity.service" ssoSource.unit];
      assert !(lib.elem ssoSource (builtins.fromJSON test.environment.etc."lucidity/backup.json".text).sources);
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
      assert !(test.systemd.services ? lucidity-matrix-alerts) && !(test.lucidity.appSecrets ? matrix-alerts-token);
      assert (production.systemd.services ? lucidity-matrix-alerts) == matrixEnabled;
      assert !matrixEnabled
      || (let
        relay = production.systemd.services.lucidity-matrix-alerts.serviceConfig;
        matrixNetwork = production.virtualisation.quadlet.networks.continuwuity.networkConfig;
      in
        relay.IPAddressDeny == "any" && relay.IPAddressAllow == ["127.0.0.1/32"] ++ matrixNetwork.subnets);
      assert (production.lucidity.appSecrets ? matrix-alerts-room) == matrixEnabled;
      assert hooks test
      == [
        {
          url = "http://127.0.0.1:8000/hook";
          send_resolved = true;
        }
      ];
      assert hooks production
      == hooks test
      ++ lib.optional matrixEnabled {
        url = "http://127.0.0.1:9386/hook";
        send_resolved = true;
        http_config = {
          follow_redirects = false;
          authorization.credentials_file = "/run/lucidity-matrix-hook/key";
        };
      };
      assert (builtins.head alerts.route.routes).repeat_interval == "24h";
      assert !production.services.grafana.enable
      && !production.services.loki.enable
      || (production.lucidity.deployment.extended_monitoring or false);
        pkgs.runCommand "lucidity-contracts" {
          nativeBuildInputs = [pkgs.git pkgs.bash (pkgs.python3.withPackages (p: [p.bcrypt p.pyjwt p.cryptography])) pkgs.jq pkgs.shellcheck pkgs.actionlint pkgs.restic pkgs.rclone];
          src = lib.fileset.toSource {
            root = ../..;
            fileset = lib.fileset.unions [../../scripts ../../tests ../../.github ../../deployments];
          };
        } ''
          cd "$src"
          python3 -B - <<'PY'
          import json
          from scripts.matrix_alerts import NAMES
          from scripts.dashboard import SEVERITY
          assert set(SEVERITY) == NAMES - {"Heartbeat", "TestAlert", "TestBackupStagingLowDisk"}
          rules = json.loads(${builtins.toJSON (builtins.head production.services.prometheus.rules)})
          assert {rule["alert"] for group in rules["groups"] for rule in group["rules"]} == NAMES - {"TestAlert", "TestBackupStagingLowDisk"}
          PY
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
