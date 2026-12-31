{
  lib,
  effectiveDNS,
  runtimeSecrets,
  ...
}: let
  tf = expression: "\${${expression}}";
  production = builtins.fromJSON (builtins.readFile ../../deployments/production.json);
  outputs = [
    "instance_id"
    "boot_ami"
    "data_volume_id"
    "host_ip"
    "backup_bucket"
    "release_bucket"
    "release_key_arn"
    "github_infra_plan_role_arn"
    "github_infra_apply_role_arn"
    "github_release_role_arn"
    "bootstrap_document"
    "bootstrap_document_version"
    "bootstrap_document_hash"
    "ecr_push_roles"
    "ecr_urls"
  ];
in {
  terraform = {
    required_version = ">= 1.10.0, < 2.0.0";
    backend.s3 = {};
    required_providers = {
      aws = {
        source = "hashicorp/aws";
        version = "~> 6.0";
      };
      cloudflare = {
        source = "cloudflare/cloudflare";
        version = "~> 5.22";
      };
    };
  };

  provider = {
    aws = {
      region = production.region;
      default_tags = [
        {
          tags = {
            Environment = production.environment;
            Project = "lucidity";
            ManagedBy = "OpenTofu";
          };
        }
      ];
    };
    cloudflare = {};
  };
  variable = lib.genAttrs ["stage" "state_bucket" "oidc_provider_arn" "cloudflare_zone_id"] (_: {
    type = "string";
    nullable = false;
  });

  # Only infrastructure inputs enter the plan. Workload releases are separate.
  module.deployment = {
    source = "./modules/deployment";
    stage = tf "var.stage";
    state_bucket = tf "var.state_bucket";
    state_key = production.state.key;
    oidc_provider_arn = tf "var.oidc_provider_arn";
    cloudflare_zone_id = tf "var.cloudflare_zone_id";
    dns = effectiveDNS;
    runtime_secrets = runtimeSecrets;
    inherit (production) instance_type root_gib data_gib cloudflare_ipv4;
    ecr_apps = production.ecr_apps or {};
    ami_efi = production.ami.efi or false;
    ami_id =
      if production.ami.id == null
      then ""
      else production.ami.id;
  };

  output = lib.genAttrs outputs (name: {value = tf "module.deployment.${name}";});
}
