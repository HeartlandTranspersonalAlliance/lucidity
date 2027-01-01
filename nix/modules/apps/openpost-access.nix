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
  mediaHeaders = ''
    access_log off;
    error_log /dev/null;
    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header Cache-Control "private, no-store" always;
    add_header X-Content-Type-Options nosniff always;
    add_header Content-Security-Policy "sandbox; default-src 'none'" always;
    add_header Referrer-Policy no-referrer always;
  '';
  mediaProxy = ''
    ${mediaHeaders}
    proxy_pass_request_headers off;
    proxy_pass_request_body off;
    proxy_set_header Content-Length "";
    proxy_set_header Host ${cfg.deployment.dns.openpost};
    proxy_set_header X-Forwarded-Proto https;
    proxy_cache off;
    proxy_buffering off;
    proxy_ignore_headers X-Accel-Redirect;
    proxy_hide_header Cache-Control;
    proxy_hide_header Expires;
    proxy_hide_header Set-Cookie;
    proxy_hide_header Content-Security-Policy;
    proxy_hide_header X-Content-Type-Options;
    proxy_pass http://127.0.0.1:${toString cfg.apps.openpost.port}$request_uri;
  '';
in {
  lucidity.openpostAccessEnabled = enabled;
  assertions = [
    {
      assertion = (!cfg.openpostPublic || valid) && cfg.apps.openpost.meshOnly == !enabled;
      message = "Public OpenPost requires production openpost_access.team and openpost_access.audience for its own Access application.";
    }
    {
      assertion = !enabled || (cfg.apps.static.enable && cfg.apps.static.hostname == cfg.deployment.dns.apps);
      message = "Public OpenPost media requires the static apps host.";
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
      # OpenPost signs the immutable object ID and expiry, not the suffix.
      map "$uri:$lucidity_media_type" $lucidity_media_allowed {
        default 0;
        ~^/media/[0-9a-f-]+[.]jpg:image/jpe?g$ 1;
        ~^/media/[0-9a-f-]+[.]png:image/png$ 1;
        ~^/media/[0-9a-f-]+[.]webp:image/webp$ 1;
        ~^/media/[0-9a-f-]+[.]mp4:video/mp4$ 1;
        ~^/media/[0-9a-f-]+[.]mov:video/quicktime$ 1;
      }
    '';
    virtualHosts.${cfg.deployment.dns.apps}.locations = {
      "^~ /media/".extraConfig = ''
        ${mediaHeaders}
        if ($request_method !~ ^(GET|HEAD)$) { return 404; }
        if ($request_uri !~ "^/media/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.](jpg|png|webp|mp4|mov)[?]exp=[1-9][0-9]{9}&sig=[0-9a-f]{64}$") { return 404; }
        if ($http_range !~ "^(?:|bytes=(?:[0-9]+-[0-9]*|-[0-9]+))$") { return 416; }
        auth_request /_lucidity_media_check;
        auth_request_set $lucidity_media_type $upstream_http_content_type;
        error_page 401 403 500 =404 @lucidity_media_denied;
        # Run the MIME check after auth_request, before forwarding any bytes.
        try_files /_lucidity_missing @lucidity_media_read;
      '';
      "= /_lucidity_media_check".extraConfig = ''
        internal;
        proxy_method HEAD;
        ${mediaProxy}
      '';
      "@lucidity_media_read".extraConfig = ''
        internal;
        if ($lucidity_media_allowed = 0) { return 404; }
        proxy_set_header Range $http_range;
        ${mediaProxy}
      '';
      "@lucidity_media_denied".extraConfig = ''
        ${mediaHeaders}
        return 404;
      '';
    };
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
