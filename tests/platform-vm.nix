{
  pkgs,
  localModule,
}:
pkgs.testers.runNixOSTest {
  name = "lucidity-platform";
  node.pkgsReadOnly = false;
  nodes.host = {lib, ...}: {
    imports = [localModule];
    virtualisation = {
      memorySize = 4096;
      cores = 2;
    };
    # No upstream access inside a hermetic Nix build. The networked local VM
    # qualification runs the real digest-pinned images separately.
    lucidity.apps = {
      openpost.enable = lib.mkForce false;
      continuwuity.enable = lib.mkForce false;
      ooye.enable = lib.mkForce false;
    };
  };
  testScript = ''
    host.start(allow_reboot=True)
    host.wait_for_unit("multi-user.target")
    host.wait_for_unit("nginx.service")
    host.wait_for_unit("prometheus.service")
    host.wait_for_unit("ntfy-sh.service")
    host.wait_until_succeeds("/etc/lucidity/health")
    host.fail("systemctl is-active docker.service")
    host.fail("systemctl is-active sshd.service")
    host.fail("systemctl is-active amazon-ssm-agent.service")
    host.fail("su -s /bin/sh nobody -c 'cat /run/lucidity/secrets/restic'")
    host.succeed("lucidity backup init")
    host.succeed("systemctl start lucidity-backup.service")
    host.succeed("test $(stat -c %a /var/cache/lucidity) = 700")
    host.succeed("env -u HOME -u XDG_CACHE_HOME lucidity backup check")
    host.succeed("lucidity backup restore latest /var/lib/lucidity-restore/drill")
    host.succeed("test -f /var/lib/lucidity-restore/drill/srv/lucidity/.backup-stage/images.json")
    host.fail("lucidity backup restore latest /srv/lucidity")
    host.fail("lucidity backup restore latest /var/lib/lucidity-restore/drill")
    boot_id = host.succeed("cat /proc/sys/kernel/random/boot_id")
    host.reboot()
    host.wait_until_succeeds("/etc/lucidity/health")
    assert host.succeed("cat /proc/sys/kernel/random/boot_id") != boot_id
    host.succeed("test -f /var/lib/lucidity-restore/drill/srv/lucidity/.backup-stage/images.json")
    host.succeed("lucidity backup check")
  '';
}
