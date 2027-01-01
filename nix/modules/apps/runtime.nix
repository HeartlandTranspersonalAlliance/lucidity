{
  config,
  lib,
  pkgs,
  ...
}: let
  apps = lib.filterAttrs (_: a: a.enable) config.lucidity.apps;
  containers = lib.filterAttrs (_: a: a.kind == "container") apps;
  native = lib.filterAttrs (_: a: a.command != null && lib.elem a.kind ["timer" "native"]) apps;
  managed = containers // native;
  jobs = lib.filterAttrs (_: a: a.kind == "timer") native;
  postgres = lib.attrNames (lib.filterAttrs (_: a: a.database) native);
  caches = lib.filterAttrs (_: a: a.cache) native;
  login = name:
    if name == "ooye"
    then name
    else "app-${name}";
  net = a: "10.89.${toString a.slot}";
  iface = a: "luc${toString a.slot}";
  idBase = a: 2000000 + (a.slot * 65536);
  mapping = a: ["0:${toString (idBase a)}:65536"];
  registry = a: builtins.head (lib.splitString "/" a.image);
  isEcr = a: lib.hasSuffix ".dkr.ecr.us-east-2.amazonaws.com" (registry a);
  matrixV22 = name: name == "continuwuity" && config.lucidity.environment == "production";
  prepareMatrix = pkgs.writeShellApplication {
    name = "lucidity-matrix-v22";
    runtimeInputs = [pkgs.coreutils pkgs.util-linux];
    text = ''
      mountpoint -q /srv/lucidity
      ${builtins.readFile ../../../scripts/matrix-v22.sh}
    '';
  };
  # Only the host-side pull gets a credential helper. Never pass the login
  # token, auth file or instance credentials into the app container.
  pullEcr = a: let
    auth = pkgs.writeText "ecr-auth.json" (builtins.toJSON {
      credHelpers.${registry a} = "ecr-login";
    });
  in
    pkgs.writeShellScript "lucidity-ecr-pull" ''
      set -eu
      export PATH=${lib.makeBinPath [pkgs.amazon-ecr-credential-helper pkgs.podman]}:$PATH
      export AWS_ECR_DISABLE_CACHE=true
      exec podman pull --policy=missing --authfile ${auth} ${lib.escapeShellArg a.image}
    '';
  deps = name: a:
    a.requires
    ++ lib.optional (a.secretFiles != {}) "lucidity-secrets.service"
    ++ lib.optional a.database "postgresql.service"
    ++ lib.optional a.cache "redis-${name}.service";
  state = a: lib.optional (a.statePath != null) a.statePath;
  secrets = name: a:
    lib.mapAttrs' (key: ref:
      lib.nameValuePair "${name}-${key}" (ref
        // lib.optionalAttrs (a.kind == "container") {
          owner = login name;
          group = login name;
        }))
    a.secretFiles;
in {
  lucidity.appSecrets = lib.mergeAttrsList (lib.mapAttrsToList secrets managed);
  users.groups = lib.mapAttrs' (name: a:
    lib.nameValuePair (login name) (
      lib.optionalAttrs (a.kind == "container") {gid = idBase a + a.containerUid;}
    ))
  managed;
  users.users = lib.mapAttrs' (name: a:
    lib.nameValuePair (login name) ({
        isSystemUser = true;
        group = login name;
        extraGroups = lib.optional a.cache "redis-${name}";
      }
      // lib.optionalAttrs (a.kind == "container") {uid = idBase a + a.containerUid;}))
  managed;

  systemd.tmpfiles.rules = lib.concatLists (lib.mapAttrsToList (
      name: a:
        lib.optional (a.statePath != null) "d ${a.statePath} 0700 ${login name} ${login name} -"
    )
    managed);

  # quadlet-nix generates the Podman units and NixOS activation triggers.
  # Only a signed Lucidity release may advance an image digest.
  virtualisation.quadlet = {
    autoUpdate.enable = false;
    networks =
      lib.mapAttrs (_: a: {
        networkConfig = {
          subnets = ["${net a}.0/24"];
          gateways = ["${net a}.1"];
          interfaceName = iface a;
          options.isolate = "true";
        };
      })
      containers;
    containers =
      lib.mapAttrs (name: a: {
        autoStart = "multi-user.target";
        unitConfig = {
          Requires = deps name a;
          # Apply the HTTPS gate before the upgraded homeserver starts.
          After = deps name a ++ lib.optional (matrixV22 name) "nginx.service";
          RequiresMountsFor = state a;
        };
        serviceConfig =
          {
            Restart = "always";
            RestartSec = "10s";
            TimeoutStopSec = "60s";
          }
          // lib.optionalAttrs (matrixV22 name || isEcr a) {
            ExecStartPre =
              lib.optional (matrixV22 name) "${lib.getExe prepareMatrix} /srv/lucidity /run"
              ++ lib.optional (isEcr a) (toString (pullEcr a));
          }
          // lib.optionalAttrs (matrixV22 name) {
            RuntimeDirectory = "lucidity-matrix-v22";
          };
        containerConfig =
          {
            inherit (a) image memory;
            pull =
              if isEcr a
              then "never"
              else "missing";
            name = name;
            networks = [config.virtualisation.quadlet.networks.${name}.ref];
            publishPorts = lib.optional (a.port != null) "127.0.0.1:${toString a.port}:${toString a.containerPort}";
            user = toString a.containerUid;
            group = toString a.containerUid;
            uidMaps = mapping a;
            gidMaps = mapping a;
            dropCapabilities = ["ALL"];
            noNewPrivileges = true;
            pidsLimit = 512;
            stopTimeout = 35;
            logDriver = "journald";
            environments = a.environment;
            volumes =
              lib.optional (a.statePath != null) "${a.statePath}:${a.dataMount}:rw"
              ++ lib.mapAttrsToList (key: _: "/run/lucidity/secrets/${name}-${key}:/run/secrets/${key}:ro") a.secretFiles;
          }
          // lib.optionalAttrs (matrixV22 name) {
            environmentFiles = ["/run/lucidity-matrix-v22/federation.env"];
          }
          // lib.optionalAttrs (name == "openpost") (let
            probe = "wget -q -O /dev/null http://127.0.0.1:${toString a.containerPort}/api/v1/health";
          in {
            # Podman's first check runs before OpenPost binds its socket. Even
            # during the start period a nonzero exit fails the transient
            # systemd unit and aborts a live NixOS switch. Retry in that unit.
            healthStartupCmd = "until ${probe}; do sleep 1; done";
            healthStartupTimeout = "60s";
            healthStartupInterval = "10s";
            healthStartupRetries = 2;
            healthStartupSuccess = 1;
            # Podman cannot rely on Docker HEALTHCHECK metadata when pulling
            # an OCI manifest. Define the probe alongside its failure action.
            healthCmd = probe;
            healthInterval = "30s";
            healthStartPeriod = "120s";
            healthTimeout = "3s";
            healthRetries = 3;
            healthOnFailure = "kill";
          });
      })
      containers;
  };

  # Aardvark DNS lives at each bridge gateway. Only the Matrix bridge can
  # reach the private appservice callback. Nginx uses loopback for OOYE.
  networking.firewall.interfaces = lib.mapAttrs' (name: a:
    lib.nameValuePair (iface a) {
      allowedUDPPorts = [53];
      allowedTCPPorts = [53] ++ lib.optional (apps ? ooye && name == "continuwuity") apps.ooye.port;
    })
  containers;

  systemd.services =
    lib.mapAttrs (name: a: {
      wantedBy = lib.optional (a.kind != "timer") "multi-user.target";
      wants = ["network-online.target"];
      after = ["network-online.target"] ++ deps name a;
      requires = deps name a;
      unitConfig.RequiresMountsFor = state a;
      environment =
        a.environment
        // lib.optionalAttrs a.database {
          PGHOST = "/run/postgresql";
          PGUSER = login name;
          PGDATABASE = login name;
        }
        // lib.optionalAttrs a.cache {REDIS_SOCKET = "/run/redis-${name}/redis.sock";};
      preStart = lib.optionalString (name == "ooye") ''
        if ! ${lib.getExe pkgs.jq} -e '
          (.guild_id | type == "string" and test("^[0-9]{17,20}$"))
          and (.space_id | type == "string" and startswith("!"))
          and (.channels | type == "object")
          and (.rooms | type == "object")
          and ((.rooms | keys) == (.channels | keys))
          and (.channels | keys | all(test("^[0-9]{17,20}$")))
          and (.channels | all(. == "chat" or . == "read_only" or . == "private_test"))
          and (.rooms | all(type == "string" and startswith("!")))
          and ([.rooms[]] | length == (unique | length))
          and (.space_id as $s | .rooms | all(. != $s))
          and (if (.channels | any(. == "private_test")) then (.channels | length) == 1 else true end)
        ' "$CREDENTIALS_DIRECTORY/policy" >/dev/null 2>&1; then
          echo "Invalid or ambiguous OOYE pairing policy" >&2
          exit 1
        fi
        if ! ${lib.getExe pkgs.jq} -e \
          --arg server ${lib.escapeShellArg config.lucidity.deployment.matrix.server_name} \
          --arg origin ${lib.escapeShellArg "https://${a.hostname}"} \
          '.id == "ooye" and .socket == 6693 and .url == "http://10.89.2.1:6693"
           and .sender_localpart == "_ooye_bot" and .ooye.namespace_prefix == "_ooye_"
           and .receive_ephemeral == true and .protocols == ["discord"]
           and .namespaces == {
             users: [{exclusive: true, regex: ("^@_ooye_.*:" + ($server | split(".") | join("\\.")) + "$")}],
             aliases: [{exclusive: true, regex: ("^#_ooye_.*:" + ($server | split(".") | join("\\.")) + "$")}]
           }
           and .as_token != .hs_token
           and ([.as_token, .hs_token] | all(type == "string" and test("^[0-9a-f]{64}$")))
           and .ooye.invite == [] and .ooye.max_file_size == 5000000
           and .ooye.discord_origin == null and .ooye.discord_cdn_origin == null
           and .ooye.server_name == $server and .ooye.bridge_origin == $origin
           and .ooye.server_origin == "http://127.0.0.1:8008"
           and ([.ooye.discord_token, .ooye.discord_client_secret, .ooye.web_password]
                | all(type == "string" and length >= 24))' \
          "$CREDENTIALS_DIRECTORY/registration" >/dev/null 2>&1; then
          echo "Invalid OOYE registration or mismatched Matrix identity" >&2
          exit 1
        fi
        install -m 0600 "$CREDENTIALS_DIRECTORY/registration" "$RUNTIME_DIRECTORY/registration"
        ln -sfn "$RUNTIME_DIRECTORY/registration" registration.yaml
      '';
      serviceConfig =
        {
          User = login name;
          Group = login name;
          ExecStart = a.command;
          Type =
            if a.kind == "timer"
            then "oneshot"
            else "simple";
          Restart =
            if a.kind == "timer"
            then "no"
            else "on-failure";
          RestartSec = "5s";
          TimeoutStopSec = "30s";
          UMask = "0077";
          MemoryMax = a.memory;
          LoadCredential = lib.mapAttrsToList (k: _: "${k}:/run/lucidity/secrets/${name}-${k}") a.secretFiles;
          ReadWritePaths = state a;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = "";
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          LockPersonality = true;
          RestrictNamespaces = true;
          RestrictSUIDSGID = true;
          RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
        }
        // lib.optionalAttrs (a.statePath != null) {WorkingDirectory = a.statePath;}
        // lib.optionalAttrs (name == "ooye") {
          RuntimeDirectory = "ooye";
          RuntimeDirectoryMode = "0700";
          LimitCORE = 0;
          # Synthetic qualification runs must never reach a live gateway.
          IPAddressDeny = lib.optionals (config.lucidity.environment == "test") ["any"];
          IPAddressAllow = lib.optionals (config.lucidity.environment == "test") ["localhost" "10.89.2.0/24"];
        };
    })
    native;
  systemd.timers =
    lib.mapAttrs (_: a: {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = a.schedule;
        Persistent = true;
      };
    })
    jobs;

  services.postgresql = lib.mkIf (postgres != []) {
    enable = true;
    package = pkgs.postgresql_17;
    settings.listen_addresses = lib.mkForce "";
    ensureDatabases = map login postgres;
    ensureUsers =
      map (name: {
        name = login name;
        ensureDBOwnership = true;
      })
      postgres;
    authentication = lib.mkForce "local all all peer";
  };
  services.redis.servers =
    lib.mapAttrs (_: _: {
      enable = true;
      port = 0;
      unixSocketPerm = 770;
      settings = {
        maxmemory = "64mb";
        maxmemory-policy = "allkeys-lru";
        save = lib.mkForce "\"\"";
      };
    })
    caches;
}
