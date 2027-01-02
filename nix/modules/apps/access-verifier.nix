{
  config,
  pkgs,
  name,
  description,
  team,
  audience,
}: let
  unit = "lucidity-${name}-access";
  socketPath = "/run/${unit}.sock";
  python = pkgs.python3.withPackages (p: [p.pyjwt p.cryptography]);
in {
  # Only pass the signed assertion. Each app has an independent verifier
  # and systemd-owned socket, with no public TCP listener.
  proxy = ''
    proxy_method GET;
    proxy_pass_request_body off;
    proxy_pass_request_headers off;
    proxy_set_header Content-Length "";
    proxy_set_header Cf-Access-Jwt-Assertion $http_cf_access_jwt_assertion;
    proxy_connect_timeout 1s;
    proxy_read_timeout 6s;
    proxy_pass http://unix:${socketPath}:/verify;
  '';
  socket = {
    wantedBy = ["sockets.target"];
    socketConfig = {
      ListenStream = socketPath;
      SocketUser = config.services.nginx.user;
      SocketMode = "0600";
    };
  };
  service = {
    description = "Verify Cloudflare Access identities for ${description}";
    wantedBy = ["multi-user.target"];
    requires = ["${unit}.socket"];
    after = ["${unit}.socket"];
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
