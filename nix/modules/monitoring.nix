{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.lucidity;
  prod = cfg.environment == "production";
  drive = prod && (cfg.deployment.drive_backup_enabled or false);
  # OpenPost requires a signed Access identity. The loopback health check
  # verifies actual readiness without treating an Access login page as success.
  probes = lib.filterAttrs (name: a: name != "openpost" && a.enable && a.hostname != null && !a.meshOnly && a.healthPath != null) cfg.apps;
  loopback = "127.0.0.1";
  rule = alert: expr: duration: summary: {
    inherit alert expr;
    for = duration;
    annotations = {
      inherit summary;
      description = "{{ $labels.instance }} {{ $labels.job }}";
    };
  };
  files = "/var/lib/lucidity-metrics";
  extended = cfg.deployment.extended_monitoring or false;
  overdue =
    "time() - lucidity_backup_timestamp > 108000 or absent(lucidity_backup_timestamp)"
    + lib.optionalString drive " or time() - lucidity_drive_backup_timestamp > 108000 or absent(lucidity_drive_backup_timestamp)";
  matrixAlerts = prod && (cfg.deployment.matrix_alerts_enabled or false);
  matrixHook = {
    url = "http://127.0.0.1:9386/hook";
    send_resolved = true;
    http_config = {
      follow_redirects = false;
      authorization.credentials_file = "/run/lucidity-matrix-hook/key";
    };
  };
  matrixSecret = key:
    lib.mkIf matrixAlerts {
      secretId = "lucidity/production/matrix";
      inherit key;
    };
in {
  lucidity.appSecrets.matrix-alerts-token = matrixSecret "alerts_access_token";
  lucidity.appSecrets.matrix-alerts-room = matrixSecret "alerts_room_id";
  lucidity.appSecrets.alertmanager-ntfy = {
    secretId = "lucidity/${cfg.environment}/monitoring";
    key = "ntfy_alertmanager_token";
  };
  services.ntfy-sh = {
    enable = true;
    environmentFile = "/run/lucidity/secrets/ntfy-publisher";
    settings = {
      base-url = "https://${cfg.deployment.dns.ntfy}";
      listen-http = "127.0.0.1:2586";
      auth-default-access = "deny-all";
      enable-login = true;
      behind-proxy = true;
    };
  };
  services.prometheus = {
    enable = true;
    listenAddress = loopback;
    retentionTime = "15d";
    extraFlags = ["--storage.tsdb.retention.size=2GB"];
    globalConfig.scrape_interval = "30s";
    exporters.node = {
      enable = true;
      listenAddress = loopback;
      enabledCollectors = ["systemd" "textfile"];
      extraFlags = ["--collector.textfile.directory=${files}"];
    };
    exporters.blackbox = {
      enable = true;
      listenAddress = loopback;
      configFile = pkgs.writeText "probes.yml" (builtins.toJSON {
        modules.https = {
          prober = "http";
          timeout = "8s";
          http = {
            preferred_ip_protocol = "ip4";
            fail_if_not_ssl = true;
          };
        };
      });
    };
    scrapeConfigs =
      [
        {
          job_name = "node";
          static_configs = [{targets = ["127.0.0.1:9100"];}];
        }
      ]
      ++ lib.optional prod {
        job_name = "public";
        metrics_path = "/probe";
        params.module = ["https"];
        static_configs = [{targets = lib.mapAttrsToList (_: a: "https://${a.hostname}${a.healthPath}") probes;}];
        relabel_configs = [
          {
            source_labels = ["__address__"];
            target_label = "__param_target";
          }
          {
            source_labels = ["__param_target"];
            target_label = "instance";
          }
          {
            target_label = "__address__";
            replacement = "127.0.0.1:9115";
          }
        ];
      };
    alertmanagers = [{static_configs = [{targets = ["127.0.0.1:9093"];}];}];
    alertmanager = {
      enable = true;
      listenAddress = loopback;
      extraFlags = ["--cluster.listen-address="];
      configuration = {
        route = {
          receiver = "ntfy";
          group_by = ["alertname" "instance"];
          repeat_interval = "4h";
          routes =
            [
              {
                receiver = "ntfy";
                matchers = ["alertname=\"Heartbeat\""];
                repeat_interval = "24h";
              }
            ]
            ++ lib.optional matrixAlerts {
              receiver = "matrix-capacity";
              matchers = [''alertname=~"BackupStagingLowDisk|BackupProjectionUnavailable|TestBackupStagingLowDisk"''];
              group_wait = "10s";
              group_interval = "1m";
            };
        };
        receivers =
          [
            {
              name = "ntfy";
              webhook_configs =
                [
                  {
                    url = "http://127.0.0.1:8000/hook";
                    send_resolved = true;
                  }
                ]
                ++ lib.optional matrixAlerts matrixHook;
            }
          ]
          ++ lib.optional matrixAlerts {
            name = "matrix-capacity";
            webhook_configs = [matrixHook];
          };
      };
    };
    alertmanager-ntfy = {
      enable = true;
      settings.ntfy = {
        baseurl = "http://127.0.0.1:2586";
        notification.topic = "lucidity-alerts";
      };
      extraConfigFiles = ["/run/lucidity/secrets/alertmanager-ntfy"];
    };
    rules = [
      (builtins.toJSON {
        groups = [
          {
            name = "lucidity";
            rules =
              [
                (rule "Heartbeat" "vector(1)" "1m" "Lucidity daily heartbeat")
                (rule "TargetDown" "up == 0 or probe_success == 0" "3m" "Public endpoint or exporter unavailable")
                (rule "UnitFailed" ''node_systemd_unit_state{state="failed"} == 1'' "2m" "Systemd unit failed")
                (rule "LowMemory" "node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes < 0.15" "5m" "Less than 15% memory available")
                (rule "LowDisk" ''node_filesystem_avail_bytes{mountpoint=~"/|/srv/lucidity"} / node_filesystem_size_bytes < 0.20'' "5m" "Less than 20% disk free")
                (rule "HighCPU" ''1 - avg(rate(node_cpu_seconds_total{mode="idle"}[5m])) > 0.85'' "15m" "CPU exceeds 85%")
                (rule "Expiry" "probe_ssl_earliest_cert_expiry - time() < 1209600" "10m" "TLS certificate expires within two weeks")
                (rule "ApplicationUnhealthy" "lucidity_healthy == 0 or absent(lucidity_healthy)" "5m" "Local application checks failed")
              ]
              ++ lib.optionals prod [
                (rule "BackupOverdue" overdue "5m" "Backup overdue")
                (rule "BackupStagingLowDisk" "lucidity_backup_projected_free_bytes / lucidity_backup_size_bytes < 0.20" "0m" "Backup staging would leave less than 20% free. Review Matrix media growth and R2.")
                (rule "BackupProjectionUnavailable" "time() - lucidity_backup_projection_timestamp_seconds > 10800 or absent(lucidity_backup_projection_timestamp_seconds)" "20m" "Backup staging capacity estimate missing or stale")
                (rule "DeploymentDrift" "lucidity_deployed == 0 or absent(lucidity_deployed)" "10m" "Deployment drift or quarantine")
              ];
          }
        ];
      })
    ];
  };

  systemd.services.ntfy-sh = {
    requires = ["lucidity-secrets.service"];
    after = ["lucidity-secrets.service"];
  };
  systemd.services.alertmanager-ntfy = {
    requires = ["lucidity-secrets.service"];
    after = ["lucidity-secrets.service" "ntfy-sh.service"];
  };
  # Alertmanager only receives an ephemeral webhook key, never a Matrix token.
  users.groups.lucidity-matrix-hook = lib.mkIf matrixAlerts {};
  systemd.services.lucidity-matrix-hook = lib.mkIf matrixAlerts {
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Group = "lucidity-matrix-hook";
      RuntimeDirectory = "lucidity-matrix-hook";
      RuntimeDirectoryMode = "0750";
      UMask = "0027";
    };
    script = ''
      ${pkgs.openssl}/bin/openssl rand -hex 32 > /run/lucidity-matrix-hook/key
      ${pkgs.coreutils}/bin/chmod 0440 /run/lucidity-matrix-hook/key
    '';
  };
  systemd.services.alertmanager = lib.mkIf matrixAlerts {
    wants = ["lucidity-matrix-hook.service"];
    after = ["lucidity-matrix-hook.service"];
    serviceConfig.SupplementaryGroups = ["lucidity-matrix-hook"];
  };
  systemd.services.lucidity-matrix-alerts = lib.mkIf matrixAlerts {
    description = "Forward sanitized alerts to the private Matrix room";
    wantedBy = ["multi-user.target"];
    requires = ["lucidity-secrets.service" "lucidity-matrix-hook.service"];
    after = ["lucidity-secrets.service" "lucidity-matrix-hook.service" "continuwuity.service"];
    partOf = ["lucidity-matrix-hook.service"];
    serviceConfig = {
      DynamicUser = true;
      LoadCredential = [
        "token:/run/lucidity/secrets/matrix-alerts-token"
        "room:/run/lucidity/secrets/matrix-alerts-room"
        "hook:/run/lucidity-matrix-hook/key"
      ];
      ExecStart = "${pkgs.python3}/bin/python3 -I -B ${../../scripts/matrix_alerts.py}";
      Restart = "on-failure";
      RestartSec = "10s";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateDevices = true;
      PrivateTmp = true;
      RestrictAddressFamilies = ["AF_INET"];
      IPAddressDeny = "any";
      # Podman translates the loopback destination to the private container
      # address before the unit's cgroup packet filter sees it. The address
      # changes on recreation, so allow only the Matrix workload's own subnet.
      IPAddressAllow = [
        "127.0.0.1/32"
        "10.89.${toString cfg.apps.continuwuity.slot}.0/24"
      ];
      LimitCORE = 0;
    };
  };
  # Keep directory walks out of the minute-by-minute health check.
  systemd.services.lucidity-backup-capacity = lib.mkIf prod {
    description = "Estimate free data volume space after local backup staging";
    unitConfig.RequiresMountsFor = "/srv/lucidity";
    path = [pkgs.coreutils];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 -I -B ${../../scripts/backup_capacity.py}";
      StateDirectory = "lucidity-metrics";
      UMask = "0077";
      Nice = 15;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "5min";
      CapabilityBoundingSet = ["CAP_DAC_READ_SEARCH"];
      NoNewPrivileges = true;
      PrivateNetwork = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ReadWritePaths = ["/run/lock"];
    };
  };
  systemd.timers.lucidity-backup-capacity = lib.mkIf prod {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "15min";
      AccuracySec = "15s";
    };
  };
  systemd.services.lucidity-collect = {
    path = [pkgs.coreutils pkgs.jq];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "lucidity-metrics";
    };
    script = ''
      health=0
      /etc/lucidity/health && health=1
      echo "lucidity_healthy $health" > ${files}/.next
      stamp=$(stat -c %Y /var/lib/lucidity/last-backup 2>/dev/null || echo 0)
      echo "lucidity_backup_timestamp $stamp" >> ${files}/.next
      ${lib.optionalString drive ''
        stamp=$(stat -c %Y /var/lib/lucidity/last-drive-backup 2>/dev/null || echo 0)
        echo "lucidity_drive_backup_timestamp $stamp" >> ${files}/.next
      ''}
      ok=0
      if jq -e --arg active "$(readlink -f /run/current-system)" \
        '.history[0].toplevel == $active and .quarantined == null and .pending == null' \
        /srv/lucidity/.gitops/state.json >/dev/null 2>&1; then ok=1; fi
      echo "lucidity_deployed $ok" >> ${files}/.next
      mv ${files}/.next ${files}/lucidity.prom
    '';
  };
  systemd.timers.lucidity-collect = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "90s";
      OnUnitActiveSec = "1min";
    };
  };
  lucidity.appSecrets.grafana-secret = lib.mkIf extended {
    secretId = "lucidity/${cfg.environment}/monitoring";
    key = "grafana_secret_key";
  };
  lucidity.appSecrets.grafana-admin = lib.mkIf extended {
    secretId = "lucidity/${cfg.environment}/monitoring";
    key = "grafana_admin_password";
  };
  systemd.services.grafana = lib.mkIf extended {
    requires = ["lucidity-secrets.service"];
    after = ["lucidity-secrets.service"];
    serviceConfig.LoadCredential = [
      "secret:/run/lucidity/secrets/grafana-secret"
      "admin:/run/lucidity/secrets/grafana-admin"
    ];
  };
  services.grafana = lib.mkIf extended {
    enable = true;
    settings.server.http_addr = loopback;
    settings.security = {
      secret_key = "$__file{/run/credentials/grafana.service/secret}";
      admin_password = "$__file{/run/credentials/grafana.service/admin}";
    };
    provision = {
      enable = true;
      datasources.settings.datasources = [
        {
          name = "Prometheus";
          type = "prometheus";
          url = "http://127.0.0.1:9090";
          access = "proxy";
        }
        {
          name = "Loki";
          type = "loki";
          url = "http://127.0.0.1:3100";
          access = "proxy";
        }
      ];
    };
  };
  services.loki = lib.mkIf extended {
    enable = true;
    configuration = {
      auth_enabled = false;
      server = {
        http_listen_address = loopback;
        grpc_listen_address = loopback;
      };
      common = {
        path_prefix = "/var/lib/loki";
        replication_factor = 1;
        ring = {
          instance_addr = loopback;
          kvstore.store = "inmemory";
        };
        storage.filesystem = {
          chunks_directory = "/var/lib/loki/chunks";
          rules_directory = "/var/lib/loki/rules";
        };
      };
      schema_config.configs = [
        {
          from = "2024-04-01";
          store = "tsdb";
          object_store = "filesystem";
          schema = "v13";
          index = {
            prefix = "index_";
            period = "24h";
          };
        }
      ];
      limits_config.retention_period = "168h";
      compactor = {
        working_directory = "/var/lib/loki/compactor";
        retention_enabled = true;
        delete_request_store = "filesystem";
      };
      analytics.reporting_enabled = false;
    };
  };
  services.alloy.enable = extended;
  environment.etc."alloy/lucidity.alloy" = lib.mkIf extended {
    text = ''
      loki.source.journal "host" {
        labels = { job = "journal" }
        forward_to = [loki.write.local.receiver]
      }
      loki.write "local" {
        endpoint {
          url = "http://127.0.0.1:3100/loki/api/v1/push"
        }
      }
    '';
  };
  services.openbao = lib.mkIf (cfg.deployment.openbao or false) {
    enable = true;
    settings = {
      listener.local = {
        type = "unix";
        address = "/run/openbao/openbao.sock";
        tls_disable = true;
      };
      storage.file.path = "/var/lib/openbao";
      disable_mlock = true;
    };
  };
}
