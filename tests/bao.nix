{
  lib,
  pkgs,
  host,
  test,
  infra,
}: let
  inherit (host.config.lucidity) deployment;
  fixture = active:
    (host.extendModules {
      modules = [{lucidity.deployment = lib.mkForce (deployment // {openbao = active;});}];
    }).config;
  disabled = fixture false;
  enabled = fixture true;
  daemon = enabled.services.openbao;
  unit = enabled.systemd.services.openbao;
  sandbox = unit.serviceConfig;
  rendered = (pkgs.formats.json {}).generate "openbao.hcl.json" daemon.settings;
  inventory = c:
    lib.unique (
      (map (item: item.secretId) (lib.attrValues c.lucidity.appSecrets))
      ++ (c.lucidity.deployment.reserved_secrets or [])
    );
  renderedUnit = enabled.systemd.units."openbao.service".text;
  inactive = c: !c.services.openbao.enable && !(c.systemd.services ? openbao);
in
  assert inactive disabled && inactive test;
  assert (deployment.openbao or false) || inactive host.config;
  assert daemon.enable && daemon.extraArgs == [] && !unit.restartIfChanged;
  assert sandbox.ExecStart == lib.escapeShellArgs [(lib.getExe daemon.package) "server" "-config" rendered];
  assert lib.all (field: lib.hasInfix field renderedUnit) ["PrivateNetwork=true" "IPAddressDeny=any" "IPAddressAllow=127.0.0.1/32" "ProtectSystem=strict"];
  assert sandbox.PrivateNetwork && sandbox.IPAddressDeny == "any" && sandbox.IPAddressAllow == ["127.0.0.1/32"];
  assert sandbox.DynamicUser && sandbox.NoNewPrivileges && sandbox.CapabilityBoundingSet == "";
  assert sandbox.MemorySwapMax == 0 && sandbox.LimitCORE == 0 && sandbox.UMask == "0077";
  assert sandbox.StateDirectory == "openbao" && sandbox.StateDirectoryMode == "0700" && sandbox.ProtectSystem == "strict";
  assert enabled.networking.firewall.allowedTCPPorts == disabled.networking.firewall.allowedTCPPorts;
  assert enabled.lucidity.appSecrets == disabled.lucidity.appSecrets && inventory enabled == inventory disabled;
  assert enabled.environment.etc."lucidity/backup.json".text == disabled.environment.etc."lucidity/backup.json".text; {
    openbao =
      pkgs.runCommand "lucidity-openbao-check" {
        nativeBuildInputs = [pkgs.jq pkgs.python3 daemon.package pkgs.secretspec];
      } ''
        jq -e --argjson expected '${builtins.toJSON (inventory disabled)}' \
          '(.module.deployment.runtime_secrets | sort) == ($expected | sort)' ${infra}
        jq -e '. == {
          ui: false, raw_storage_endpoint: false,
          api_addr: "http://127.0.0.1:8200", cluster_addr: "https://127.0.0.1:8201",
          listener: {tcp: {type:"tcp", address:"127.0.0.1:8200", cluster_address:"127.0.0.1:8201", tls_disable:true}},
          storage: {raft: {path:"/var/lib/openbao/raft", node_id:"lucidity-1"}}
        }' ${rendered}
        python3 -I -B ${./bao}/verify.py ${rendered}
        cp ${rendered} "$out"
      '';
    openbao-vm = pkgs.testers.runNixOSTest {
      name = "lucidity-bao-startup";
      nodes.host = {lib, ...}: {
        imports = [../nix/modules/openbao.nix];
        options.lucidity.deployment = lib.mkOption {type = lib.types.attrs;};
        config = {
          lucidity.deployment.openbao = true;
          environment.systemPackages = [pkgs.curl pkgs.jq];
          virtualisation.memorySize = 1024;
        };
      };
      testScript = ''
        host.start()
        host.wait_for_unit("openbao.service", timeout=90)
        probe = "curl --max-time 3 -fsS http://127.0.0.1:8200/v1/sys/init"
        host.fail(probe)
        host.succeed("systemd-run --wait --collect --pipe -p PrivateNetwork=yes "
                     "-p JoinsNamespaceOf=openbao.service -- " + probe + " | jq -e '.initialized == false'")
        host.succeed("test $(stat -c %a /var/lib/openbao/raft) = 700")
      '';
    };
  }
