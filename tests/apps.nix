{
  lib,
  pkgs,
  production,
  test,
  withAccess,
}: let
  inherit (production.lucidity) apps appSecrets deployment;
  quadlets = production.virtualisation.quadlet;
  startsAtBoot = system: name: let
    cfg = system.virtualisation.quadlet;
    unit = system.systemd.services.${name};
  in
    cfg.enable
    && !cfg.autoUpdate.enable
    && cfg.containers.${name}.rawConfig == null
    && cfg.networks.${name}.rawConfig == null
    && lib.elem "multi-user.target" unit.wantedBy
    && unit.overrideStrategy == "asDropin"
    && unit.unitConfig ? X-QuadletNixConfigHash;
  openpost = quadlets.containers.openpost.containerConfig;
  matrix = quadlets.containers.continuwuity.containerConfig;
  nginx = production.services.nginx;
  matrixGate = nginx.virtualHosts.${deployment.dns.matrix}.extraConfig;
  backup = builtins.fromJSON production.environment.etc."lucidity/backup.json".text;
  virtualHost = nginx.virtualHosts.${deployment.dns.openpost};
  protected = withAccess {
    team = "test-team";
    audience = lib.concatStrings (lib.replicate 64 "a");
  };
  unconfigured = withAccess {};
  accessHost = protected.services.nginx.virtualHosts.${deployment.dns.openpost};
  media = protected.services.nginx.virtualHosts.${deployment.dns.apps}.locations;
  files = lib.filterAttrs (name: _: lib.hasPrefix "containers/systemd/" name) production.environment.etc;
  units = pkgs.linkFarm "lucidity-quadlets" (lib.mapAttrsToList (name: f: {
      name = builtins.baseNameOf name;
      path = pkgs.writeText (builtins.baseNameOf name) f.text;
    })
    files);
in
  assert lib.all (system: lib.all (startsAtBoot system) ["openpost" "continuwuity"]) [production test];
  assert openpost.publishPorts == ["127.0.0.1:8090:8080"];
  assert lib.all (system: let
    probe = system.virtualisation.quadlet.containers.openpost.containerConfig;
  in
    probe.healthOnFailure
    == "kill"
    && lib.hasInfix "http://127.0.0.1:8080/api/v1/health" probe.healthCmd
    && probe.healthStartupCmd == "until ${probe.healthCmd}; do sleep 1; done"
    && probe.healthStartupTimeout == "60s"
    && probe.healthStartupInterval == "10s"
    && probe.healthStartupRetries == 2
    && probe.healthStartupSuccess == 1)
  [production test];
  assert matrix.publishPorts == ["127.0.0.1:8008:8008"];
  assert lib.filter (lib.hasPrefix "/srv/lucidity/") matrix.volumes == ["/srv/lucidity/continuwuity-v22:/var/lib/continuwuity:rw"];
  assert lib.elem {
    unit = "continuwuity.service";
    statePath = "/srv/lucidity/continuwuity-v22";
  }
  backup.sources;
  assert !(matrix.environments ? CONTINUWUITY_ALLOW_FEDERATION);
  assert matrix.environmentFiles
  == ["/run/lucidity-matrix-v22/federation.env"]
  ++ lib.optional (deployment.matrix_sso_enabled or false) "/run/lucidity-matrix-v22/recovery.env";
  assert test.lucidity.apps.continuwuity.statePath == "/srv/lucidity/continuwuity";
  assert test.lucidity.apps.continuwuity.environment.CONTINUWUITY_ALLOW_FEDERATION == "true";
  assert lib.all (name: name == deployment.dns.matrix || !(lib.hasInfix "lucidity-matrix-v22" nginx.virtualHosts.${name}.extraConfig)) (lib.attrNames nginx.virtualHosts);
  assert openpost.networks != matrix.networks && openpost.uidMaps != matrix.uidMaps;
  assert lib.hasInfix "@sha256:" openpost.image && lib.hasInfix "@sha256:" matrix.image;
  assert appSecrets.openpost-jwt.owner != "root";
  assert openpost.environments.OPENPOST_APP_URL == "https://${deployment.dns.openpost}";
  assert apps.openpost.meshOnly == !production.lucidity.openpostPublic;
  assert openpost.environments.OPENPOST_DISABLE_REGISTRATIONS == "true";
  assert (!apps.openpost.meshOnly || lib.hasInfix "$lucidity_admin" virtualHost.extraConfig);
  assert !(test.systemd.services ? lucidity-openpost-access);
  assert unconfigured.lucidity.apps.openpost.meshOnly && !(unconfigured.systemd.services ? lucidity-openpost-access);
  assert lib.any (a: !a.assertion && lib.hasPrefix "Public OpenPost requires" a.message) unconfigured.assertions;
  assert !protected.lucidity.apps.openpost.meshOnly && protected.systemd.services ? lucidity-openpost-access;
  assert protected.systemd.sockets.lucidity-openpost-access.socketConfig.SocketMode == "0600";
  assert lib.hasInfix "auth_request /_lucidity_openpost_access;" accessHost.locations."/".extraConfig;
  assert lib.hasInfix "internal;" accessHost.locations."= /_lucidity_openpost_access".extraConfig;
  assert accessHost.locations."^~ /api/v1/internal/".return == "404";
  assert protected.virtualisation.quadlet.containers.openpost.containerConfig.environments.OPENPOST_MEDIA_URL == "https://${deployment.dns.apps}/media";
  assert lib.all (system: !(system.lucidity.apps.openpost.environment ? OPENPOST_MEDIA_URL) && !(system.services.nginx.virtualHosts.${system.lucidity.deployment.dns.apps}.locations ? "^~ /media/")) [test unconfigured];
  assert lib.hasInfix "auth_request /_lucidity_media_check;" media."^~ /media/".extraConfig;
  assert lib.hasInfix "proxy_method HEAD;" media."= /_lucidity_media_check".extraConfig;
  assert lib.hasInfix "if ($lucidity_media_allowed = 0)" media."@lucidity_media_read".extraConfig;
  assert lib.hasInfix "proxy_set_header Range $http_range;" media."@lucidity_media_read".extraConfig;
  assert lib.all (name: lib.all (setting: lib.hasInfix setting media.${name}.extraConfig) ["internal;" "proxy_pass_request_headers off;" "proxy_pass_request_body off;" "proxy_cache off;" "access_log off;" "no-store" "nosniff" "sandbox"]) ["= /_lucidity_media_check" "@lucidity_media_read"];
  assert lib.all (name: name == deployment.dns.openpost || !(protected.services.nginx.virtualHosts.${name}.locations ? "= /_lucidity_openpost_access")) (lib.attrNames protected.services.nginx.virtualHosts);
  assert !(lib.hasInfix deployment.dns.openpost (builtins.toJSON protected.services.prometheus.scrapeConfigs));
  assert matrix.environments.CONTINUWUITY_ALLOW_REGISTRATION == lib.boolToString production.lucidity.matrixBootstrap;
  assert matrix.environments.CONTINUWUITY_SERVER_NAME == deployment.matrix.server_name;
  assert virtualHost.forceSSL && virtualHost.useACMEHost == deployment.dns.apps;
  assert production.security.acme.certs.${deployment.dns.apps}.dnsProvider == "cloudflare";
  assert production.security.acme.certs.${deployment.dns.apps}.webroot == null;
  assert production.security.acme.certs.${deployment.dns.apps}.credentialFiles.CF_DNS_API_TOKEN_FILE == "/run/lucidity/secrets/cloudflare-dns";
  assert lib.elem "nginx.service" production.security.acme.certs.${deployment.dns.apps}.reloadServices;
  assert lib.elem "lucidity-secrets.service" production.systemd.services."acme-order-renew-${deployment.dns.apps}".requires;
  assert !(test.lucidity.appSecrets ? cloudflare-dns) && test.security.acme.certs == {};
  assert test.systemd.services ? lucidity-test-tls;
  assert !apps.ooye.enable || production.systemd.services.ooye.serviceConfig.User == "ooye";
    pkgs.runCommand "lucidity-apps" {} ''
      export QUADLET_UNIT_DIRS=${units}
      ${pkgs.podman}/libexec/podman/quadlet -dryrun > generated
      grep -Fq '127.0.0.1:8090:8080' generated
      grep -Fq 'http://127.0.0.1:8080/api/v1/health' generated
      grep -Fq -- '--health-startup-cmd' generated
      grep -Fq -- '--health-startup-timeout' generated
      grep -Fq '127.0.0.1:8008:8008' generated
      grep -Fq 'bin/lucidity-matrix-v22 /srv/lucidity /run' generated
      grep -Fq 'After=nginx.service' generated
      grep -Fq '/srv/lucidity/continuwuity-v22:/var/lib/continuwuity:rw' generated
      grep -Fq -- '--env-file /run/lucidity-matrix-v22/federation.env' generated
      ${lib.optionalString (deployment.matrix_sso_enabled or false) ''
        grep -Fq -- '--env-file /run/lucidity-matrix-v22/recovery.env' generated
        grep -Fq 'bin/lucidity-matrix-recovery' generated
      ''}
      grep -Fq 'lucidity-secrets.service' generated
      grep -Fq 'Requires=openpost-network.service' generated
      grep -Fq 'Requires=continuwuity-network.service' generated
      cp generated "$out"

      # nginx -t binds its listeners. Use unprivileged ports only in the
      # sandbox copy. The VM exercises the original HTTPS listener on 443.
      ${pkgs.openssl}/bin/openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -nodes -days 1 -subj /CN=localhost -keyout key.pem -out cert.pem
      cp cert.pem fullchain.pem
      cp cert.pem chain.pem
      PATH=${lib.makeBinPath [nginx.package pkgs.curl]}:$PATH bash ${./test-matrix-v22.sh} \
        ${../scripts/matrix-v22.sh} ${pkgs.writeText "matrix-https-gate" matrixGate}
      for source in ${production.environment.etc."nginx/nginx.conf".source} ${test.environment.etc."nginx/nginx.conf".source} ${protected.environment.etc."nginx/nginx.conf".source}; do
        sed -e '/^[[:space:]]*listen[[:space:]]/s/:443\>/:8443/' \
          -e '/^[[:space:]]*listen[[:space:]]/s/:80\>/:8080/' \
          -e "s|/run/nginx/nginx.pid|$PWD/nginx.pid|g" \
          -e "s|/var/lib/acme/${deployment.dns.apps}/|$PWD/|g" \
          -e "s|/run/lucidity-tls/|$PWD/|g" "$source" > nginx.conf
        ${nginx.package}/bin/nginx -e stderr -p "$PWD" -c "$PWD/nginx.conf" -t
      done
      ${pkgs.python3}/bin/python3 -I -B ${./test_openpost_media.py} \
        ${nginx.package}/bin/nginx ${import ./openpost-media.nix {inherit pkgs;}}
    ''
