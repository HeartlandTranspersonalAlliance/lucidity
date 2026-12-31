{
  config,
  lib,
  pkgs,
  ...
}: {
  assertions = [
    {
      assertion = config.lucidity.environment == "test";
      message = "Only synthetic deployments may run as the local VM.";
    }
  ];
  virtualisation = {
    memorySize = 4096;
    cores = 2;
    diskSize = 16384;
    graphics = false;
    forwardPorts = [
      {
        from = "host";
        host.address = "127.0.0.1";
        host.port = 8443;
        guest.port = 443;
      }
    ];
  };
  systemd.services.lucidity-qualification = {
    environment.VM_LOAD_PYTHON = "${pkgs.python3}/bin/python3";
    environment.VM_LOAD_SCRIPT = "${../../scripts/vm-load.py}";
    wantedBy = ["multi-user.target"];
    after = ["network-online.target" "lucidity-secrets.service" "nginx.service"];
    wants = ["network-online.target"];
    unitConfig.ConditionKernelCommandLine = "lucidity.duration";
    serviceConfig = {
      Type = "simple";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
      ExecStart = "/run/current-system/sw/bin/bash ${../../scripts/qualify-vm.sh}";
    };
  };
  services.getty.autologinUser = "root";
  networking.firewall.allowedTCPPorts = lib.mkForce [443];
}
