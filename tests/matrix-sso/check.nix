{
  lib,
  pkgs,
  host,
  test,
}: let
  inherit (host.config.lucidity) deployment;
  fixture = enabled:
    (host.extendModules {
      modules = [
        {
          lucidity.deployment = lib.mkForce (deployment // {matrix_sso_enabled = enabled;});
        }
      ];
    }).config;
  disabled = fixture false;
  enabled = fixture true;
  dex = enabled.systemd.services.lucidity-matrix-sso;
  nginx = enabled.services.nginx;
  internal = nginx.virtualHosts.matrix-sso-backchannel;
  issuer = "https://${deployment.dns.matrix}/_auth";
  quadlet = enabled.virtualisation.quadlet.containers.continuwuity;
  matrix = quadlet.containerConfig;
  env = matrix.environments;
  python = pkgs.python3.withPackages (p: [p.bcrypt p.cryptography p.pyjwt p.pyyaml]);
  src = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [../../nix/matrix-sso ./verify.py];
  };
in
  assert lib.all (cfg:
    !(cfg.systemd.services ? lucidity-matrix-sso)
    && !(cfg.lucidity.appSecrets ? continuwuity-oidc)
    && !(cfg.lucidity.apps.continuwuity.environment ? CONTINUWUITY_OAUTH__OIDC__CLIENT_ID)
    && !(cfg.services.nginx.virtualHosts ? matrix-sso-backchannel)) [test disabled];
  assert dex.requires == ["lucidity-secrets.service"] && lib.length dex.serviceConfig.LoadCredential == 4;
  assert dex.serviceConfig.User == "lucidity-matrix-sso" && dex.serviceConfig.ReadWritePaths == ["/srv/lucidity/matrix-sso"];
  assert enabled.lucidity.appSecrets.continuwuity-oidc.owner == "app-continuwuity";
  assert env.CONTINUWUITY_OAUTH__OIDC__DISCOVERY_URL == issuer;
  assert env.CONTINUWUITY_OAUTH__OIDC__CLIENT_ID == "lucidity-matrix";
  assert env.CONTINUWUITY_OAUTH__OIDC__PROMPT_FOR_LOCALPART == "true";
  assert env.CONTINUWUITY_ALLOW_REGISTRATION == "false";
  assert !(env ? CONTINUWUITY_ADMINS_LIST) && !(env ? CONTINUWUITY_OAUTH__OIDC__CLIENT_SECRET);
  assert env.CONTINUWUITY_OAUTH__OIDC__CLIENT_SECRET_FILE == "/run/secrets/oidc";
  assert lib.elem "/run/lucidity/secrets/continuwuity-oidc:/run/secrets/oidc:ro" matrix.volumes;
  assert lib.all (dep: lib.elem dep quadlet.unitConfig.After) ["lucidity-secrets.service" "nginx.service" "lucidity-matrix-sso.service"];
  assert lib.hasSuffix "/bin/lucidity-matrix-sso-ready" (builtins.head quadlet.serviceConfig.ExecStartPre);
  assert lib.hasSuffix "/bin/lucidity-matrix-recovery" (lib.last quadlet.serviceConfig.ExecStartPre);
  assert lib.elem "/run/lucidity-matrix-v22/recovery.env" matrix.environmentFiles;
  assert lib.elem "/run/lucidity-matrix-v22/federation.env" matrix.environmentFiles;
  assert matrix.addHosts == ["${deployment.dns.matrix}:10.89.2.1"];
  assert (builtins.head internal.listen).addr == "10.89.2.1" && internal.locations."/".return == "404";
  assert internal.serverName == deployment.dns.matrix && internal.onlySSL;
  assert lib.hasInfix "iifname \"luc2\" ip saddr 10.89.2.0/24 ip daddr 10.89.2.1 tcp dport 443 accept" enabled.networking.firewall.extraInputRules;
  assert lib.hasInfix "/srv/lucidity/.matrix-sso-public" nginx.virtualHosts.${deployment.dns.matrix}.locations."/".extraConfig;
  assert lib.all (name: lib.elem name [deployment.dns.matrix "matrix-sso-backchannel"] || !(nginx.virtualHosts.${name}.locations ? "^~ /_auth/")) (lib.attrNames nginx.virtualHosts);
    pkgs.runCommand "lucidity-matrix-login-rehearsal" {} ''
      test -x ${dex.serviceConfig.ExecStart}
      test -f ${dex.environment.DEX_FRONTEND_DIR}/templates/login.html
      test -x ${builtins.head quadlet.serviceConfig.ExecStartPre}
      test -s ${enabled.environment.etc."nginx/nginx.conf".source}
      grep -F '1475999a-5ce3-44c8-af13-6953bf8d0ec6' ${../../scripts/matrix-recovery.sh}
      bash ${../test-matrix-recovery.sh} ${../../scripts/matrix-recovery.sh}
      ${python}/bin/python3 -I -B ${src}/tests/matrix-sso/verify.py \
        ${pkgs.dex-oidc}/bin/dex ${pkgs.nginx}/bin/nginx
      touch "$out"
    ''
