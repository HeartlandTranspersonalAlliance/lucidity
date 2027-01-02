{
  config,
  lib,
  pkgs,
  ...
}: let
  apps = lib.filterAttrs (_: a: a.enable) config.lucidity.apps;
  verify = lib.optionalString (config.lucidity.environment == "test") "--cacert /run/lucidity-tls/cert.pem";
  probe = name: a:
    ''
      systemctl is-active --quiet ${lib.escapeShellArg a.unit} || { echo "${name} unit is not active" >&2; exit 1; }
    ''
    + lib.optionalString (a.healthPath != null) ''
      curl -fsS --noproxy '*' --connect-timeout 3 --max-time 8 ${verify} \
        --resolve '${a.hostname}:443:127.0.0.1' 'https://${a.hostname}${a.healthPath}' \
        ${
        if name == "openpost"
        then "| jq -e '.status == \"ready\" and .database == \"ok\"' >/dev/null"
        else if name == "continuwuity"
        then "| jq -e '.versions | length > 0' >/dev/null"
        else "> /dev/null"
      }
    '';
in {
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "lucidity-app-health";
      runtimeInputs = [pkgs.systemd pkgs.curl pkgs.jq];
      text = ''
        systemctl is-active --quiet nginx.service
        systemctl is-active --quiet alertmanager.service
        systemctl is-active --quiet alertmanager-ntfy.service
        ${lib.optionalString (config.systemd.services ? lucidity-openpost-access) ''
          systemctl is-active --quiet lucidity-openpost-access.socket
          systemctl is-active --quiet lucidity-openpost-access.service
        ''}
        ${lib.optionalString (config.systemd.services ? lucidity-dashboard-access) ''
          systemctl is-active --quiet lucidity-dashboard-access.socket
          systemctl is-active --quiet lucidity-dashboard-access.service
          systemctl is-active --quiet lucidity-dashboard.timer
          # A direct request from this host must still require an Access JWT.
          code=$(curl -sS --noproxy '*' --connect-timeout 3 --max-time 8 -o /dev/null -w '%{http_code}' \
            --resolve '${apps.dashboard.hostname}:443:127.0.0.1' 'https://${apps.dashboard.hostname}/snapshot.json')
          [[ $code == 403 ]] || { echo "Dashboard Access check failed" >&2; exit 1; }
        ''}
        ${lib.optionalString (config.systemd.services ? lucidity-matrix-alerts) ''
          systemctl is-active --quiet lucidity-matrix-alerts.service
        ''}
        ${lib.concatStringsSep "\n" (lib.mapAttrsToList probe apps)}
      '';
    })
  ];
}
