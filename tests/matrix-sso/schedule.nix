{runner}:
assert builtins.isString runner && builtins.match "/([a-zA-Z0-9_+][a-zA-Z0-9_.+-]*/)*[a-zA-Z0-9_+][a-zA-Z0-9_.+-]*" runner != null; {
  # Manual starts and timer ticks target the same foreground oneshot. Systemd
  # coalesces concurrent starts. Never pull Matrix up during a stopped backup.
  systemd.services.lucidity-matrix-board = {
    description = "Reconcile Matrix board privileges";
    wants = ["network-online.target"];
    after = ["network-online.target" "continuwuity.service"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = runner;
      TimeoutStartSec = "5min";
      TimeoutStopSec = "15s";
      User = "root";
      Group = "root";
      StateDirectory = "lucidity-matrix-board";
      StateDirectoryMode = "0700";
      UMask = "0077";
      StandardOutput = "null";
      StandardError = "null";
      LimitCORE = 0;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
    };
  };
  systemd.timers.lucidity-matrix-board = {
    wantedBy = ["timers.target"];
    timerConfig = {
      Unit = "lucidity-matrix-board.service";
      OnCalendar = "*-*-* *:00/15:00 UTC";
      AccuracySec = "1s";
      Persistent = true;
    };
  };
}
