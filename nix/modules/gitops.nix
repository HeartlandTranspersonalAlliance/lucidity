{
  config,
  pkgs,
  ...
}: let
  gitops = pkgs.writeShellApplication {
    name = "lucidity-gitops";
    runtimeInputs = [
      pkgs.python3
      pkgs.awscli2
      config.nix.package
      pkgs.systemd
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      if [[ "$EUID" != 0 ]]; then
        echo 'Run lucidity-gitops as root' >&2
        exit 1
      fi
      exec python3 -I ${../../scripts/gitops.py} "$@"
    '';
  };
in {
  # The stock EC2 module replays user data on every boot. Once provisioned,
  # only the signed reconciler should activate another host generation.
  virtualisation.amazon-init.enable = false;
  environment.systemPackages = [gitops];
  environment.etc."lucidity/firmware-mode".text =
    if config.ec2.efi
    then "uefi"
    else "legacy-bios";

  systemd.services.lucidity-gitops = {
    description = "Reconcile the approved Lucidity NixOS generation";
    after = ["network-online.target" "amazon-ssm-agent.service"];
    wants = ["network-online.target"];
    unitConfig = {
      RequiresMountsFor = "/srv/lucidity";
      ConditionPathExists = "/var/lib/lucidity-bootstrap/environment";
    };
    # A new generation may update this unit during its own health checks.
    restartIfChanged = false;
    stopIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${gitops}/bin/lucidity-gitops reconcile";
      TimeoutStartSec = "32min";
      UMask = "0077";
    };
  };

  systemd.timers.lucidity-gitops = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitInactiveSec = "5min";
      AccuracySec = "15s";
    };
  };
}
