{
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.lucidity) deployment;
  option = type: default: mkOption {inherit type default;};
  optional = type: option (types.nullOr type) null;
  app = types.submodule ({
    name,
    config,
    ...
  }: {
    options = {
      enable = option types.bool true;
      kind = mkOption {type = types.enum ["container" "native" "static" "timer"];};
      unit = option types.str (
        if config.kind == "static"
        then "nginx.service"
        else if config.kind == "timer"
        then "${name}.timer"
        else "${name}.service"
      );
      hostname = optional (types.strMatching "[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+");
      port = optional types.port;
      healthPath = optional (types.strMatching "/[a-zA-Z0-9_./-]*");
      maxUpload = option (types.strMatching "[0-9]+[kKmMgG]") "20M";
      meshOnly = option types.bool false;
      root = optional types.path;
      command = optional types.str;
      schedule = optional types.str;
      environment = option (types.attrsOf types.str) {};
      secretFiles = option (types.attrsOf (types.submodule {
        options = {
          secretId = mkOption {type = types.str;};
          key = mkOption {type = types.str;};
        };
      })) {};
      requires = option (types.listOf types.str) [];
      memory = option (types.strMatching "[0-9]+[MG]") "512M";
      statePath = optional (types.strMatching "/srv/lucidity/[a-z0-9-]+");
      backup = option types.bool (config.statePath != null);
      database = lib.mkEnableOption "a dedicated PostgreSQL database with local peer authentication";
      cache = lib.mkEnableOption "a private Redis socket";
      image = optional (types.strMatching "[a-z0-9.-]+/[a-z0-9._/-]+@sha256:[a-f0-9]{64}");
      containerPort = optional types.port;
      dataMount = optional (types.strMatching "/[a-zA-Z0-9_/-]+");
      # The slot fixes a private bridge subnet and disjoint subordinate ID range.
      slot = optional (types.ints.between 1 254);
      containerUid = option (types.ints.between 1 65535) 1000;
    };
  });
  apps = lib.filterAttrs (_: a: a.enable) config.lucidity.apps;
  stateName = name:
    if name == "continuwuity" && config.lucidity.environment == "production"
    then "continuwuity-v22"
    else name;
  unique = field: let
    vals = builtins.filter (v: v != null) (map (a: a.${field}) (lib.attrValues apps));
  in
    builtins.length vals == builtins.length (lib.unique vals);
in {
  imports = [
    ./apps/workloads.nix
    ./apps/runtime.nix
    ./apps/edge.nix
    ./apps/matrix-sso.nix
    ./apps/dashboard.nix
    ./apps/openpost-access.nix
    ./apps/health.nix
  ];

  options.lucidity = {
    apps = option (types.attrsOf app) {};
    openpostPublic = option types.bool (deployment.openpost_public or false);
    openpostAccessEnabled = mkOption {
      type = types.bool;
      readOnly = true;
      description = "Production OpenPost has a configured Access verifier.";
    };
    matrixBootstrap = option types.bool (deployment.matrix_bootstrap or false);
  };

  config.assertions =
    [
      {
        assertion = lib.all unique ["hostname" "port" "statePath" "slot"];
        message = "Lucidity apps must have unique hostnames, loopback ports, state paths and container slots.";
      }
      {
        assertion = !(apps ? ooye) || apps ? continuwuity;
        message = "OOYE requires the Continuwuity bridge network.";
      }
    ]
    ++ lib.mapAttrsToList (name: a: {
      assertion =
        builtins.match "[a-z][a-z0-9-]{0,22}" name
        != null
        && lib.all (k: builtins.match "[a-z][a-z0-9-]+" k != null) (lib.attrNames a.secretFiles)
        && (a.hostname == null || a.kind == "static" || a.port != null)
        && (a.healthPath == null || a.hostname != null)
        && (!a.backup || a.statePath != null)
        && (a.statePath == null || a.statePath == "/srv/lucidity/${stateName name}")
        && (a.kind != "static" || (a.root != null && a.hostname != null && a.statePath == null && a.secretFiles == {}))
        && (a.kind != "timer" || (a.schedule != null && a.command != null && a.hostname == null))
        && (a.kind != "native" || a.command != null || name == "ntfy")
        && (a.command == null || lib.elem a.kind ["native" "timer"])
        && (a.kind == "container" || a.image == null)
        && (a.image
          == null
          || !lib.hasInfix ".dkr.ecr." a.image
          || builtins.match "[0-9]{12}[.]dkr[.]ecr[.]us-east-2[.]amazonaws[.]com/lucidity/apps/${name}@sha256:[a-f0-9]{64}" a.image != null)
        && (!(a.database || a.cache) || a.command != null)
        && (a.kind
          != "container"
          || (
            a.image
            != null
            && a.slot != null
            && ((a.statePath == null) == (a.dataMount == null))
            && ((a.port == null) == (a.containerPort == null))
          ));
      message = "Invalid Lucidity app ${name}. Check the required fields and state path for ${a.kind} in docs/applications.md.";
    })
    apps;
}
