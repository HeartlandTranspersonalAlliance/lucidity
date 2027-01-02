{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.lucidity;
  enabled = cfg.environment == "production" && (cfg.deployment.matrix_sso_enabled or false);
  host = cfg.deployment.dns.matrix;
  issuer = "https://${host}/_auth";
  slot = toString cfg.apps.continuwuity.slot;
  gateway = "10.89.${slot}.1";
  data = "/srv/lucidity/matrix-sso";
  secret = key: {
    secretId = "lucidity/production/matrix-sso";
    inherit key;
  };
  web = pkgs.runCommand "lucidity-matrix-sso-web" {} ''
    cp -r --no-preserve=mode ${pkgs.dex-oidc}/share/web "$out"
    cp -r ${../../matrix-sso/overlay}/. "$out/"
  '';
  dex = pkgs.writeShellScript "lucidity-matrix-sso" ''
    set -eu
    cd "$CREDENTIALS_DIRECTORY"
    GOOGLE_BROKER_CLIENT_ID=$(<google-id)
    GOOGLE_BROKER_CLIENT_SECRET=$(<google-secret)
    MATRIX_BROKER_CLIENT_SECRET=$(<matrix-secret)
    MATRIX_RECOVERY_BCRYPT=$(<recovery)
    export GOOGLE_BROKER_CLIENT_ID GOOGLE_BROKER_CLIENT_SECRET MATRIX_BROKER_CLIENT_SECRET MATRIX_RECOVERY_BCRYPT
    exec ${pkgs.dex-oidc}/bin/dex serve ${../../matrix-sso/dex.yaml}
  '';
  # Continuwuity discovers its provider once at startup. Wait for both Dex
  # and the trusted HTTPS virtual host before touching the migration gate.
  ready = pkgs.writeShellApplication {
    name = "lucidity-matrix-sso-ready";
    runtimeInputs = [pkgs.curl pkgs.jq];
    text = ''
      fetch() {
        curl -qfs --noproxy '*' --connect-timeout 2 --max-time 4 \
          --resolve '${host}:443:127.0.0.1' "${issuer}/$1"
      }
      for _ in {1..20}; do
        if fetch .well-known/openid-configuration | jq -e --arg issuer '${issuer}' \
          '.issuer == $issuer and .authorization_endpoint == ($issuer + "/auth") and
           .jwks_uri == ($issuer + "/keys") and .token_endpoint == ($issuer + "/token")' >/dev/null \
          && fetch keys | jq -e '.keys | length > 0' >/dev/null; then
          exit 0
        fi
        sleep 1
      done
      echo 'Matrix sign-in discovery or signing keys unavailable' >&2
      exit 1
    '';
  };
  proxy = builtins.readFile ../../matrix-sso/routes.server.conf;
  gate = builtins.readFile ../../matrix-sso/gate.conf;
  recovery = pkgs.writeShellApplication {
    name = "lucidity-matrix-recovery";
    runtimeInputs = [pkgs.bash pkgs.coreutils pkgs.util-linux];
    text = ''
      mountpoint -q /srv/lucidity
      exec bash ${../../../scripts/matrix-recovery.sh} /srv/lucidity /var/lib/lucidity /run "$@"
    '';
  };
in {
  config = lib.mkIf enabled {
    assertions = [
      {
        assertion = cfg.apps.continuwuity.enable && !cfg.matrixBootstrap && host == "matrix.heartlandta.org" && cfg.deployment.matrix.server_name == "heartlandta.org";
        message = "Matrix sign-in requires the production issuer and completed local bootstrap.";
      }
      {
        assertion = lib.all (a: !a.enable || a.port != 5556) (lib.attrValues cfg.apps);
        message = "Matrix sign-in reserves loopback port 5556.";
      }
    ];

    lucidity.appSecrets = {
      matrix-sso-google-id = secret "google_client_id";
      matrix-sso-google-secret = secret "google_client_secret";
      matrix-sso-recovery = secret "recovery_bcrypt";
    };
    lucidity.apps.continuwuity = {
      secretFiles.oidc = secret "matrix_client_secret";
      environment = {
        CONTINUWUITY_OAUTH__OIDC__DISCOVERY_URL = issuer;
        CONTINUWUITY_OAUTH__OIDC__CLIENT_ID = "lucidity-matrix";
        CONTINUWUITY_OAUTH__OIDC__CLIENT_SECRET_FILE = "/run/secrets/oidc";
        CONTINUWUITY_OAUTH__OIDC__PROMPT_FOR_LOCALPART = "true";
        CONTINUWUITY_OAUTH__OIDC__PROVIDER_NAME = "Google Workspace";
        # The default info level logs subjects and account identifiers.
        CONTINUWUITY_LOG = "warn,conduwuit_service::oidc=off,conduwuit_web=off";
      };
    };
    environment.systemPackages = [recovery];
    virtualisation.quadlet.containers.continuwuity = {
      unitConfig = {
        Wants = ["lucidity-matrix-sso.service" "nginx.service"];
        After = ["lucidity-matrix-sso.service"];
      };
      serviceConfig.ExecStartPre = lib.mkMerge [
        (lib.mkBefore [(lib.getExe ready)])
        (lib.mkAfter [(lib.getExe recovery)])
      ];
      containerConfig.environmentFiles = ["/run/lucidity-matrix-v22/recovery.env"];
      containerConfig.addHosts = ["${host}:${gateway}"];
    };

    users.groups.lucidity-matrix-sso = {};
    users.users.lucidity-matrix-sso = {
      isSystemUser = true;
      group = "lucidity-matrix-sso";
    };
    systemd.tmpfiles.rules = ["d ${data} 0700 lucidity-matrix-sso lucidity-matrix-sso -"];
    systemd.services.lucidity-matrix-sso = {
      description = "Matrix Google sign-in and private recovery";
      wantedBy = ["multi-user.target"];
      requires = ["lucidity-secrets.service"];
      wants = ["network-online.target"];
      after = ["network-online.target" "lucidity-secrets.service" "systemd-tmpfiles-setup.service" "systemd-tmpfiles-resetup.service"];
      unitConfig.RequiresMountsFor = data;
      environment = {
        DEX_FRONTEND_DIR = web;
        SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      };
      serviceConfig = {
        User = "lucidity-matrix-sso";
        Group = "lucidity-matrix-sso";
        ExecStart = dex;
        LoadCredential = [
          "google-id:/run/lucidity/secrets/matrix-sso-google-id"
          "google-secret:/run/lucidity/secrets/matrix-sso-google-secret"
          "matrix-secret:/run/lucidity/secrets/continuwuity-oidc"
          "recovery:/run/lucidity/secrets/matrix-sso-recovery"
        ];
        UMask = "0077";
        Restart = "always";
        RestartSec = "5s";
        # Dex callback and provider errors can include sensitive responses.
        StandardOutput = "null";
        StandardError = "null";
        LimitCORE = 0;
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [data];
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
        CapabilityBoundingSet = "";
        ProtectControlGroups = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        RestrictSUIDSGID = true;
      };
    };

    # Reach only the bridge gateway on the Matrix interface. Nginx routes
    # this destination separately on its existing wildcard HTTPS socket.
    networking.firewall.extraInputRules = ''
      iifname "luc${slot}" ip saddr 10.89.${slot}.0/24 ip daddr ${gateway} tcp dport 443 accept
    '';
    services.nginx = {
      commonHttpConfig = builtins.readFile ../../matrix-sso/routes.http.conf;
      virtualHosts = {
        ${host} = {
          extraConfig = ''
            access_log off;
            error_log /dev/null;
          '';
          locations = {
            "/".extraConfig = lib.mkBefore gate;
            "^~ /_auth/".extraConfig = gate + proxy;
          };
        };
        matrix-sso-backchannel = {
          serverName = host;
          onlySSL = true;
          listen = [
            {
              addr = gateway;
              port = 443;
              ssl = true;
            }
          ];
          useACMEHost = cfg.deployment.dns.apps;
          extraConfig = ''
            access_log off;
            error_log /dev/null;
          '';
          locations = {
            "/".return = "404";
            "^~ /_auth/".extraConfig =
              ''
                if ($host != "${host}") { return 404; }
                set $endpoint "$request_method:$request_uri";
                if ($endpoint !~ "^(GET:/_auth/([.]well-known/openid-configuration|keys)|POST:/_auth/token)$") { return 404; }
              ''
              + proxy;
          };
        };
      };
    };
  };
}
