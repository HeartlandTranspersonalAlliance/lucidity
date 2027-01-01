{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (config.lucidity) deployment environment;
  production = environment == "production";
  web = lib.filterAttrs (_: a: a.enable && a.hostname != null) config.lucidity.apps;
  hosts = map (a: a.hostname) (lib.attrValues web);
  primary = deployment.dns.apps;
  tls =
    if production
    then {useACMEHost = primary;}
    else {
      sslCertificate = "/run/lucidity-tls/cert.pem";
      sslCertificateKey = "/run/lucidity-tls/key.pem";
    };
  proxy = a: {
    proxyPass = "http://127.0.0.1:${toString a.port}";
    proxyWebsockets = true;
    extraConfig = ''
      client_max_body_size ${a.maxUpload};
      proxy_request_buffering off;
      proxy_buffering off;
      proxy_read_timeout 3600s;
      proxy_set_header Host $host;
      proxy_set_header X-Forwarded-Host $host;
      proxy_set_header X-Real-IP $remote_addr;
      proxy_set_header X-Forwarded-For $remote_addr;
      proxy_set_header X-Forwarded-Proto $scheme;
      proxy_set_header Forwarded "";
    '';
  };
  vhost = name: a:
    lib.nameValuePair a.hostname (tls
      // {
        forceSSL = true;
        extraConfig =
          ''
            add_header Strict-Transport-Security "max-age=31536000" always;
            add_header X-Content-Type-Options nosniff always;
            add_header Referrer-Policy strict-origin-when-cross-origin always;
          ''
          + lib.optionalString a.meshOnly ''
            if ($lucidity_admin = 0) { return 403; }
          ''
          + lib.optionalString (production && name == "continuwuity") ''
            # Only direct loopback health checks may bypass the migration gate.
            open_file_cache off;
            set $matrix_closed 1;
            if (-f /run/lucidity-matrix-v22/public) { set $matrix_closed 0; }
            set $matrix_probe "$realip_remote_addr:$request_method:$uri";
            if ($matrix_probe ~ "^(127[.]0[.]0[.]1|::1):GET:/_matrix/(client/versions|federation/v1/version|key/v2/server)$") { set $matrix_closed 0; }
            if ($matrix_closed) { return 503; }
          '';
      }
      // (
        if a.kind == "static"
        then {
          root = toString a.root;
        }
        else {
          locations =
            {"/" = proxy a;}
            // lib.optionalAttrs (name == "ooye") {
              "^~ /_matrix/".return = "404";
              "^~ /transactions/".return = "404";
            }
            // lib.optionalAttrs (name == "openpost") {
              "= /api/v1/internal".return = "404";
              "^~ /api/v1/internal/".return = "404";
            };
        }
      ));
in {
  services.nginx = {
    enable = true;
    recommendedTlsSettings = true;
    recommendedOptimisation = true;
    recommendedGzipSettings = true;
    serverTokens = false;
    commonHttpConfig =
      ''
        # Only the direct socket peer can qualify for the onboarding exception.
        geo $realip_remote_addr $lucidity_admin {
          default 0;
          127.0.0.1/32 1;
          ::1/128 1;
          100.96.0.0/16 1;
        }
        # Omit query strings, OAuth codes, cookies and request bodies.
        log_format lucidity '$host $request_method $status $body_bytes_sent $request_time';
        access_log syslog:server=unix:/dev/log,tag=nginx_access lucidity;
      ''
      + lib.optionalString production ''
        real_ip_header CF-Connecting-IP;
        ${lib.concatMapStringsSep "\n" (cidr: "set_real_ip_from ${cidr};") deployment.cloudflare_ipv4}
      '';
    virtualHosts =
      lib.mapAttrs' vhost web
      // {
        "_" = {
          default = true;
          rejectSSL = true;
          extraConfig = "return 444;";
        };
      };
  };

  lucidity.appSecrets.cloudflare-dns = lib.mkIf production {
    secretId = "lucidity/${environment}/cloudflare";
    key = "dns_api_token";
  };
  security.acme = lib.mkIf production {
    acceptTerms = true;
    certs.${primary} = {
      group = "nginx";
      extraDomainNames = lib.remove primary hosts;
      dnsProvider = "cloudflare";
      credentialFiles.CF_DNS_API_TOKEN_FILE = "/run/lucidity/secrets/cloudflare-dns";
    };
  };
  systemd.services = {
    "acme-order-renew-${primary}" = lib.mkIf production {
      requires = ["lucidity-secrets.service"];
      after = ["lucidity-secrets.service"];
    };
    lucidity-test-tls = lib.mkIf (!production) {
      description = "Create a disposable local TLS certificate for Lucidity VM tests";
      before = ["nginx.service"];
      requiredBy = ["nginx.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "nginx";
        Group = "nginx";
        RuntimeDirectory = "lucidity-tls";
        RuntimeDirectoryMode = "0755";
      };
      script = ''
        ${lib.getExe pkgs.openssl} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
          -nodes -days 30 -subj '/CN=${primary}' \
          -addext 'subjectAltName=${lib.concatMapStringsSep "," (host: "DNS:${host}") (lib.unique ([primary] ++ hosts))}' \
          -keyout /run/lucidity-tls/key.pem -out /run/lucidity-tls/cert.pem
      '';
    };
  };
}
