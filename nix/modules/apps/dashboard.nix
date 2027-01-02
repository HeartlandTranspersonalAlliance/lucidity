{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (config.lucidity) deployment environment;
  requested = deployment ? dashboard_access || deployment.dns ? dashboard;
  hostname = deployment.dns.dashboard or "";
  access = deployment.dashboard_access or {};
  team = access.team or "";
  audience = access.audience or "";
  enabled =
    environment
    == "production"
    && hostname == "dashboard.heartlandta.org"
    && builtins.match "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?" team != null
    && builtins.match "[a-f0-9]{64}" audience != null
    && audience != (deployment.openpost_access.audience or "");
  verifier = import ./access-verifier.nix {
    inherit config pkgs team audience;
    name = "dashboard";
    description = "the Lucidity dashboard";
  };
  files = pkgs.linkFarm "lucidity-dashboard" (map (name: {
    inherit name;
    path = ../../../dashboard + "/${name}";
  }) ["index.html" "dashboard.css" "dashboard.js"]);
  snapshot = "/run/lucidity-dashboard/snapshot.json";
  protected = ''
    if ($request_method !~ ^(GET|HEAD)$) { return 404; }
    if ($request_uri != "$uri$is_args$args") { return 404; }
    auth_request /_lucidity_dashboard_access;
  '';
in {
  assertions = [
    {
      assertion = !requested || enabled;
      message = "The dashboard requires its production hostname, a valid Access team and its own audience distinct from OpenPost.";
    }
    {
      assertion = !enabled || (config.services.prometheus.listenAddress == "127.0.0.1" && config.services.prometheus.port == 9090);
      message = "Dashboard snapshots require local Prometheus on port 9090.";
    }
  ];

  lucidity.apps.dashboard = lib.mkIf enabled {
    kind = "static";
    inherit hostname;
    root = files;
    # Public probing would measure the Access login page.
    healthPath = null;
  };
  services.nginx.virtualHosts = lib.mkIf enabled {
    ${hostname} = {
      extraConfig = ''
        error_log /dev/null;
        add_header Cache-Control "private, no-store" always;
        add_header X-Frame-Options DENY always;
        add_header Cross-Origin-Resource-Policy same-origin always;
        add_header Permissions-Policy "camera=(), microphone=(), geolocation=()" always;
        add_header Content-Security-Policy "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'" always;
      '';
      locations = {
        "/".return = "404";
        "= /" = {
          extraConfig = protected;
          tryFiles = "/index.html =404";
        };
        "= /dashboard.js".extraConfig = protected;
        "= /dashboard.css".extraConfig = protected;
        "= /snapshot.json" = {
          alias = snapshot;
          extraConfig =
            protected
            + ''
              disable_symlinks on;
              open_file_cache off;
            '';
        };
        # No loopback or mesh exception. Never proxy queries to Prometheus.
        "= /_lucidity_dashboard_access".extraConfig = ''
          internal;
          access_log off;
          ${verifier.proxy}
        '';
      };
    };
  };
  systemd.sockets.lucidity-dashboard-access = lib.mkIf enabled verifier.socket;
  systemd.services.lucidity-dashboard-access = lib.mkIf enabled verifier.service;

  # New files inherit nginx's group from the setgid directory. The collector
  # does not join that group (which also grants access to the TLS keys).
  users.groups.lucidity-dashboard = lib.mkIf enabled {};
  users.users.lucidity-dashboard = lib.mkIf enabled {
    isSystemUser = true;
    group = "lucidity-dashboard";
  };
  systemd.tmpfiles.rules = lib.mkIf enabled [
    "d /run/lucidity-dashboard 2750 lucidity-dashboard ${config.services.nginx.group} -"
  ];
  systemd.services.lucidity-dashboard = lib.mkIf enabled {
    description = "Collect a read-only Lucidity dashboard snapshot";
    after = ["systemd-tmpfiles-setup.service" "systemd-tmpfiles-resetup.service" "prometheus.service"];
    serviceConfig = {
      Type = "oneshot";
      User = "lucidity-dashboard";
      Group = "lucidity-dashboard";
      ReadWritePaths = ["/run/lucidity-dashboard"];
      UMask = "0027";
      ExecStart = "${pkgs.python3}/bin/python3 -I -B ${../../../scripts/dashboard.py} ${snapshot}";
      TimeoutStartSec = "45s";
      MemoryMax = "96M";
      TasksMax = 16;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      RestrictAddressFamilies = ["AF_INET"];
      IPAddressDeny = "any";
      IPAddressAllow = ["127.0.0.1/32"];
      LimitCORE = 0;
    };
  };
  systemd.timers.lucidity-dashboard = lib.mkIf enabled {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "15s";
      OnUnitActiveSec = "60s";
      AccuracySec = "1s";
    };
  };
}
