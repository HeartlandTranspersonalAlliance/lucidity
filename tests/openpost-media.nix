{pkgs}: let
  inherit (pkgs) lib;
  dns = {
    apps = "apps.example.org";
    openpost = "openpost.example.org";
  };
  # Only the signed media locations, with a synthetic Access configuration.
  access = import ../nix/modules/apps/openpost-access.nix {
    inherit lib pkgs;
    config.lucidity = {
      environment = "production";
      openpostPublic = true;
      deployment = {
        inherit dns;
        openpost_access = {
          team = "test-team";
          audience = lib.concatStrings (lib.replicate 64 "a");
        };
      };
      apps.openpost = {
        enable = true;
        hostname = dns.openpost;
        port = 8090;
      };
    };
  };
  fixture = import (pkgs.path + "/nixos/lib/eval-config.nix") {
    inherit pkgs;
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      {
        system.stateVersion = "26.05";
        services.nginx = {
          enable = true;
          commonHttpConfig =
            ''
              access_log probe.log;
              log_not_found off;
              client_body_temp_path body;
              proxy_temp_path proxy;
              fastcgi_temp_path fastcgi;
              uwsgi_temp_path uwsgi;
              scgi_temp_path scgi;
            ''
            + access.services.nginx.content.commonHttpConfig;
          virtualHosts.${dns.apps} = {
            inherit (access.services.nginx.content.virtualHosts.${dns.apps}) locations;
            root = "/var/empty";
            listen = [
              {
                addr = "127.0.0.1";
                port = 18189;
              }
            ];
          };
        };
      }
    ];
  };
in
  assert access.lucidity.openpostAccessEnabled;
    fixture.config.environment.etc."nginx/nginx.conf".source
