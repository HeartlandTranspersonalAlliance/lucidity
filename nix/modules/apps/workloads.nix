{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (config.lucidity) deployment environment matrixBootstrap openpostAccessEnabled;
  inherit (deployment) dns;
  pinned = name: let
    inherit (deployment.workloads.${name}) repository digest platform;
  in
    assert platform == "linux/amd64"; "${repository}@${digest}";
  secret = app: key: {
    secretId = "lucidity/${environment}/${app}";
    inherit key;
  };
  # Keep the existing OOYE mitigation for unsafe image loaders.
  sharpGuard = pkgs.writeText "sharp-workaround.cjs" ''
    const {createRequire} = require("node:module")
    const requireFromOoye = createRequire(process.env.OOYE_ROOT + "/package.json")
    const sharp = requireFromOoye("sharp")
    sharp.block({operation: ["VipsForeignLoadNsgif", "VipsForeignLoadTiff", "VipsForeignLoadVips"]})
  '';
in {
  lucidity.apps = {
    openpost = {
      kind = "container";
      image = pinned "openpost";
      slot = 1;
      hostname = dns.openpost;
      port = 8090;
      containerPort = 8080;
      healthPath = "/api/v1/ready";
      statePath = "/srv/lucidity/openpost";
      dataMount = "/data";
      memory = "1280M";
      maxUpload = "100M";
      meshOnly = !openpostAccessEnabled;
      secretFiles = {
        jwt = secret "openpost" "jwt_secret";
        encryption = secret "openpost" "encryption_key";
      };
      environment =
        {
          OPENPOST_APP_URL = "https://${dns.openpost}";
          OPENPOST_EDITION = "selfhost";
          OPENPOST_TRUSTED_PROXY_CIDRS = "10.89.1.1/32";
          OPENPOST_JWT_SECRET_FILE = "/run/secrets/jwt";
          OPENPOST_ENCRYPTION_KEY_FILE = "/run/secrets/encryption";
          OPENPOST_DIAGNOSTICS_ENABLED = "false";
          OPENPOST_UPDATE_CHECK_ENABLED = "false";
          OPENPOST_TELEMETRY_ENABLED = "false";
        }
        // lib.optionalAttrs (environment == "production") {
          OPENPOST_DISABLE_REGISTRATIONS = "true";
        }
        // lib.optionalAttrs openpostAccessEnabled {
          OPENPOST_MEDIA_URL = "https://${dns.apps}/media";
        };
    };

    continuwuity = {
      kind = "container";
      image = pinned "continuwuity";
      slot = 2;
      hostname = dns.matrix;
      port = 8008;
      containerPort = 8008;
      healthPath = "/_matrix/client/versions";
      # Older generations must keep their own pre-migration RocksDB tree.
      statePath =
        if environment == "production"
        then "/srv/lucidity/continuwuity-v22"
        else "/srv/lucidity/continuwuity";
      dataMount = "/var/lib/continuwuity";
      memory = "960M";
      maxUpload = "100M";
      meshOnly = matrixBootstrap;
      secretFiles = lib.optionalAttrs matrixBootstrap {
        registration = secret "matrix" "registration_token";
      };
      environment =
        {
          CONTINUWUITY_SERVER_NAME = deployment.matrix.server_name;
          CONTINUWUITY_DATABASE_PATH = "/var/lib/continuwuity";
          CONTINUWUITY_ADDRESS = "0.0.0.0";
          CONTINUWUITY_PORT = "8008";
          CONTINUWUITY_DB_CACHE_CAPACITY_MB = "128";
          CONTINUWUITY_ALLOW_REGISTRATION = lib.boolToString matrixBootstrap;
          CONTINUWUITY_WELL_KNOWN__CLIENT = "https://${dns.matrix}";
          CONTINUWUITY_WELL_KNOWN__SERVER = "${dns.matrix}:443";
        }
        # In production the cutover guard supplies the only federation setting.
        // lib.optionalAttrs (environment != "production") {
          CONTINUWUITY_ALLOW_FEDERATION = "true";
        }
        // lib.optionalAttrs matrixBootstrap {
          CONTINUWUITY_REGISTRATION_TOKEN_FILE = "/run/secrets/registration";
        };
    };

    ooye = {
      kind = "native";
      # Only the separate avatar listener is proxied on the public apps host.
      meshOnly = true;
      hostname = dns.bridge;
      port = 6693;
      healthPath = "/static/htmx.js";
      maxUpload = "5M";
      command = lib.getExe (pkgs.writeShellApplication {
        name = "lucidity-ooye";
        text = ''
          # Keep private room IDs out of the public source, store and unit.
          policy=$(<"$CREDENTIALS_DIRECTORY/policy")
          export LUCIDITY_OOYE_POLICY="$policy"
          exec ${lib.getExe pkgs.ooye}
        '';
      });
      requires = ["continuwuity.service"];
      statePath = "/srv/lucidity/ooye";
      secretFiles.registration = secret "ooye" "registration";
      secretFiles.policy = secret "ooye" "policy";
      environment = {
        LUCIDITY_AVATAR_ORIGIN = "https://${dns.apps}";
        NODE_ENV = "production";
        NODE_OPTIONS = "--require=${sharpGuard}" + lib.optionalString (environment == "test") " --require=${../../../tests/ooye-offline.cjs}";
      };
    };

    # The monitoring module owns the daemon and backup policy.
    ntfy = {
      kind = "native";
      hostname = dns.ntfy;
      port = 2586;
      unit = "ntfy-sh.service";
      healthPath = "/v1/health";
    };

    static = {
      kind = "static";
      hostname = dns.apps;
      healthPath = "/";
      root = pkgs.linkFarm "lucidity-public" (map (name: {
          inherit name;
          path = ../../../static + "/${name}";
        }) [
          "index.html"
          "publishing/index.html"
          "publishing/publishing.css"
          "publishing/privacy/index.html"
          "publishing/terms/index.html"
        ]);
    };
  };
}
