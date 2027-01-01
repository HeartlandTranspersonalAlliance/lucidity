{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.lucidity;
  access = cfg.deployment.openpost_access or {};
  team = access.team or "";
  audience = access.audience or "";
  valid =
    cfg.environment
    == "production"
    && cfg.apps.openpost.enable
    && cfg.apps.openpost.hostname == cfg.deployment.dns.openpost
    && builtins.match "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?" team != null
    && builtins.match "[a-f0-9]{64}" audience != null;
  enabled = cfg.openpostPublic && valid;
  socket = "/run/lucidity-openpost-access.sock";
  python = pkgs.python3.withPackages (p: [p.pyjwt p.cryptography]);
in {
  lucidity.openpostAccessEnabled = enabled;
  assertions = [
    {
      assertion = (!cfg.openpostPublic || valid) && cfg.apps.openpost.meshOnly == !enabled;
      message = "Public OpenPost requires production openpost_access.team and openpost_access.audience for its own Access application.";
    }
  ];

  services.nginx = lib.mkIf enabled {
    commonHttpConfig = ''
      # Keep OpenPost session cookies but remove the Access session cookie.
      map $http_cookie $lucidity_openpost_cookie {
        default $http_cookie;
        "~*^CF_Authorization=[^;]*(?:; *)?(.*)$" "$1";
        "~*^(.+?); *CF_Authorization=[^;]*(.*)$" "$1$2";
      }
    '';
    virtualHosts.${cfg.deployment.dns.openpost} = {
      # Nginx errors can include the original URL and OAuth callback query.
      # Keep the existing status-only access log for this virtual host.
      extraConfig = "error_log /dev/null;";
      locations."/".extraConfig = ''
        # Evaluate the direct socket peer on the original request, before
        # entering the subrequest. A forwarded client address grants no access.
        set $lucidity_openpost_private $lucidity_admin;
        auth_request /_lucidity_openpost_access;
        proxy_set_header Cf-Access-Jwt-Assertion "";
        proxy_set_header Cf-Access-Authenticated-User-Email "";
        proxy_set_header Cookie $lucidity_openpost_cookie;
      '';
      locations."= /_lucidity_openpost_access".extraConfig = ''
        internal;
        access_log off;
        if ($lucidity_openpost_private = 1) { return 204; }
        proxy_method GET;
        proxy_pass_request_body off;
        proxy_pass_request_headers off;
        proxy_set_header Content-Length "";
        proxy_set_header Cf-Access-Jwt-Assertion $http_cf_access_jwt_assertion;
        proxy_connect_timeout 1s;
        proxy_read_timeout 6s;
        proxy_pass http://unix:${socket}:/verify;
      '';
    };
  };

  # PID 1 owns the socket. No TCP listener or shared application credentials.
  systemd.sockets.lucidity-openpost-access = lib.mkIf enabled {
    wantedBy = ["sockets.target"];
    socketConfig = {
      ListenStream = socket;
      SocketUser = config.services.nginx.user;
      SocketMode = "0600";
    };
  };
  systemd.services.lucidity-openpost-access = lib.mkIf enabled {
    description = "Verify Cloudflare Access identities for OpenPost";
    wantedBy = ["multi-user.target"];
    requires = ["lucidity-openpost-access.socket"];
    after = ["lucidity-openpost-access.socket"];
    environment = {
      ACCESS_TEAM = team;
      ACCESS_AUDIENCE = audience;
      SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    };
    serviceConfig = {
      ExecStart = "${python}/bin/python3 -I -B ${../../../scripts/openpost_access.py}";
      DynamicUser = true;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
      LimitCORE = 0;
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };
}
