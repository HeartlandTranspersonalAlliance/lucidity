{
  modulesPath,
  config,
  ...
}: {
  imports = ["${modulesPath}/virtualisation/amazon-image.nix"];
  ec2.efi = config.lucidity.deployment.ami.efi or false;
  services.amazon-ssm-agent.enable = true;
  fileSystems."/srv/lucidity" = {
    device = "/dev/disk/by-label/LUCIDITY_DATA";
    fsType = "ext4";
    options = ["nodev" "nosuid" "noatime" "x-systemd.device-timeout=90s"];
  };
  boot.loader.grub.configurationLimit = 5;
  services.fstrim.enable = true;
}
