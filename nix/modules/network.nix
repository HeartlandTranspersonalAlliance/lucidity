{
  config,
  lib,
  ...
}: let
  cfg = config.lucidity;
  prod = cfg.environment == "production";
  secret = key: {
    secretId = "lucidity/production/nebula";
    inherit key;
    owner = "nebula-mesh";
  };
in {
  networking = {
    nftables.enable = true;
    firewall = {
      enable = true;
      allowedTCPPorts = [];
      interfaces.nebula1.allowedTCPPorts = [22 443];
      extraInputRules = lib.optionalString prod ''
        ip saddr { ${lib.concatStringsSep ", " cfg.deployment.cloudflare_ipv4} } tcp dport 443 accept
      '';
    };
    # Block instance credentials from container bridge networks, including IPv6.
    nftables.tables.lucidity = {
      family = "inet";
      content = ''
        chain guard {
          type filter hook forward priority -150; policy accept;
          ip daddr 169.254.169.254 drop
          ip6 daddr fd00:ec2::254 drop
        }
      '';
    };
  };
  services.openssh = {
    enable = prod;
    openFirewall = false;
    authorizedKeysFiles = lib.mkForce ["/run/lucidity/secrets/admin-key"];
    settings = {
      PermitRootLogin = lib.mkForce "no";
      AllowUsers = ["admin"];
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };
  users.users.admin = {
    isNormalUser = true;
    extraGroups = ["wheel"];
  };
  security.sudo.wheelNeedsPassword = false;

  lucidity.appSecrets = lib.mkIf prod {
    admin-key = {
      secretId = "lucidity/production/admin";
      key = "ssh_public_key";
      mode = "0444";
    };
    nebula-ca = secret "ca";
    nebula-host = secret "cert";
    nebula-key = secret "key";
  };
  services.nebula.networks.mesh = lib.mkIf prod {
    isLighthouse = true;
    isRelay = true;
    listen.port = 4242;
    tun.device = "nebula1";
    ca = "/run/lucidity/secrets/nebula-ca";
    cert = "/run/lucidity/secrets/nebula-host";
    key = "/run/lucidity/secrets/nebula-key";
    settings.pki.blocklist = cfg.deployment.revoked_certificates or [];
    firewall = {
      inbound = map (port: {
        inherit port;
        proto = "tcp";
        groups = ["admin"];
      }) [22 443];
      outbound = [
        {
          port = "any";
          proto = "any";
          host = "any";
        }
      ];
    };
  };
  systemd.services."nebula@mesh" = lib.mkIf prod {
    requires = ["lucidity-secrets.service"];
    after = ["lucidity-secrets.service"];
  };
}
