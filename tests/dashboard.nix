{
  lib,
  pkgs,
  host,
  test,
}: let
  inherit (host.config.lucidity) deployment;
  hostname = "dashboard.heartlandta.org";
  sample = {
    team = "test-team";
    audience = lib.concatStrings (lib.replicate 64 "d");
  };
  inventory =
    deployment
    // {
      dns = deployment.dns // {dashboard = hostname;};
      dashboard_access = sample;
    };
  # Exercise the production modules with synthetic Access identifiers.
  system = (host.extendModules {modules = [{lucidity.deployment = lib.mkForce inventory;}];}).config;
  invalid = access: let
    module = import ../nix/modules/apps/dashboard.nix {
      inherit lib pkgs;
      config.lucidity = {
        environment = "production";
        deployment = inventory // {dashboard_access = access;};
      };
    };
  in
    !(builtins.head module.assertions).assertion && !module.services.nginx.virtualHosts.condition;
  nginx = system.services.nginx;
  vhost = nginx.virtualHosts.${hostname};
  collector = system.systemd.services.lucidity-dashboard.serviceConfig;
  socket = system.systemd.sockets.lucidity-dashboard-access.socketConfig;
  verifier = system.systemd.services.lucidity-dashboard-access;
  python = pkgs.python3.withPackages (p: [p.pyjwt p.cryptography]);
  # Reuse the generated Nginx locations and run them only on loopback.
  fixture = import (pkgs.path + "/nixos/lib/eval-config.nix") {
    inherit pkgs;
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      {
        system.stateVersion = "26.05";
        services.nginx = {
          enable = true;
          commonHttpConfig = ''
            access_log off;
            client_body_temp_path body;
            proxy_temp_path proxy;
            fastcgi_temp_path fastcgi;
            uwsgi_temp_path uwsgi;
            scgi_temp_path scgi;
          '';
          virtualHosts.${hostname} = {
            inherit (vhost) locations root extraConfig;
            listen = [
              {
                addr = "127.0.0.1";
                port = 18190;
              }
            ];
          };
        };
      }
    ];
  };
in
  assert invalid {};
  assert invalid (sample // {team = "untrusted.example";});
  assert invalid (sample // {audience = "invalid";});
  assert invalid (sample // {audience = deployment.openpost_access.audience;});
  assert !(test.lucidity.apps ? dashboard) && !(test.systemd.services ? lucidity-dashboard-access);
  assert vhost.forceSSL && vhost.useACMEHost == inventory.dns.apps;
  assert lib.elem hostname system.security.acme.certs.${inventory.dns.apps}.extraDomainNames;
  assert !(lib.hasInfix hostname (builtins.toJSON system.services.prometheus.scrapeConfigs));
  assert system.networking.firewall.allowedTCPPorts == [];
  assert collector.User == "lucidity-dashboard" && collector.User != nginx.user;
  assert collector.ReadWritePaths == ["/run/lucidity-dashboard"];
  assert lib.elem "d /run/lucidity-dashboard 2750 lucidity-dashboard ${nginx.group} -" system.systemd.tmpfiles.rules;
  assert lib.all (unit: lib.elem unit system.systemd.services.lucidity-dashboard.after) ["systemd-tmpfiles-setup.service" "systemd-tmpfiles-resetup.service"];
  assert collector.Group != nginx.group && !(lib.elem nginx.group system.users.users.${collector.User}.extraGroups);
  assert collector.NoNewPrivileges && collector.ProtectSystem == "strict" && !(collector ? LoadCredential);
  assert collector.RestrictAddressFamilies == ["AF_INET"] && collector.IPAddressDeny == "any" && collector.IPAddressAllow == ["127.0.0.1/32"];
  assert system.systemd.timers.lucidity-dashboard.timerConfig.OnUnitActiveSec == "60s";
  assert socket.ListenStream == "/run/lucidity-dashboard-access.sock" && socket.SocketUser == nginx.user && socket.SocketMode == "0600";
  assert verifier.environment.ACCESS_TEAM == sample.team && verifier.environment.ACCESS_AUDIENCE == sample.audience;
  assert lib.hasInfix "openpost_access.py" verifier.serviceConfig.ExecStart;
    pkgs.runCommand "lucidity-dashboard-check" {} ''
      ${python}/bin/python3 -I -B ${./dashboard-routes.py} \
        ${nginx.package}/bin/nginx ${fixture.config.environment.etc."nginx/nginx.conf".source} \
        ${vhost.root} ${../scripts/openpost_access.py}
      touch "$out"
    ''
