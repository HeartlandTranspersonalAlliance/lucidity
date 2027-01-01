{
  modulesPath,
  config,
  ...
}: {
  imports = ["${modulesPath}/virtualisation/amazon-image.nix"];
  ec2.efi = config.lucidity.deployment.ami.efi or false;
  services.amazon-ssm-agent.enable = true;
  # IPv4 link-local fallback on Podman veths can route EC2 metadata
  # (169.254.169.254) away from the primary interface and break SSM.
  networking.dhcpcd.denyInterfaces = ["veth*"];
  fileSystems."/srv/lucidity" = {
    device = "/dev/disk/by-label/LUCIDITY_DATA";
    fsType = "ext4";
    options = ["nodev" "nosuid" "noatime" "x-systemd.device-timeout=90s"];
  };
  boot.loader.grub.configurationLimit = 5;
  services.fstrim.enable = true;
}
