#!/usr/bin/env bash
# The deployment contract and the exact plan are the only mutable inputs to CI.
set -euo pipefail
umask 077

fail() { printf 'lucidity infra: %s\n' "$*" >&2; exit 2; }
root=$(git rev-parse --show-toplevel)
cd "$root"
contract=deployments/production.json
action=${1:-help}
stage=${3:-}
plan_dir=$root/.lucidity/plan

case "$action" in
    help|-h|--help)
        echo "infra check | ami-discover production | output production | plan|apply production foundation|compute|edge|quarantine"
        exit ;;
    check) [[ $# == 1 ]] || fail "check takes no environment" ;;
    ami-discover|output) [[ $# == 2 && $2 == production ]] || fail "$action production" ;;
    plan|apply)
        [[ $# == 3 && $2 == production && $stage =~ ^(foundation|compute|edge|quarantine)$ ]] ||
            fail "expected production and a valid stage" ;;
    *) fail "unknown action. Run infra --help" ;;
esac

jq -e '.environment=="production" and .region=="us-east-2" and
    .state.key=="lucidity/production/nixos.tfstate" and .ami.owner=="535002876703" and
    .ami.epoch==1 and .ami.architecture=="x86_64"' "$contract" >/dev/null ||
    fail "unexpected AWS account boundary, state key, region or AMI contract"
if [[ $action == ami-discover ]]; then
    # Discovery suggests candidates. Never update a pin or use the newest AMI implicitly.
    aws ec2 describe-images --region us-east-2 --owners 535002876703 --filters \
        'Name=name,Values=determinate/nixos/epoch-1/*' 'Name=architecture,Values=x86_64' \
        'Name=state,Values=available' 'Name=root-device-type,Values=ebs' \
        'Name=virtualization-type,Values=hvm' 'Name=ena-support,Values=true' --output json |
        jq -e '[.Images[] | {id:.ImageId, name:.Name, created:.CreationDate,
            deprecates:.DeprecationTime, boot_mode:(.BootMode // "legacy-bios"),
            efi:(.BootMode=="uefi" or .BootMode=="uefi-preferred")}]
            | sort_by(.created) | reverse | if length==0 then error("no compatible AMIs") else . end'
    exit
fi

# A fresh directory avoids accidentally loading local tfvars, plans or overrides.
mkdir -p .lucidity
work=$(mktemp -d "$root/.lucidity/infra.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
prepare() {
    local stack=$1 dir=$work/$1 config
    mkdir -p "$dir"
    config=$(nix build --no-link --no-write-lock-file --print-out-paths ".#$stack")
    cp "$config" "$dir/config.tf.json"
    cp -R tofu/modules "$dir/"
    if [[ $stack == state ]]; then
        cp tofu/state.lock.hcl "$dir/.terraform.lock.hcl"
    else
        cp tofu/.terraform.lock.hcl "$dir/"
        # Declarative imports must be in the root module.
        if jq -e '.module.deployment.runtime_secrets | index("lucidity/production/matrix-sso") != null' "$dir/config.tf.json" >/dev/null; then
            cp tofu/matrix-sso.tf "$dir/"
        fi
    fi
    cp scripts/gitops.py "$dir/bootstrap.py"
}

if [[ $action == check ]]; then
    tofu fmt -check -recursive tofu
    tofu fmt -check -recursive nix/infra/tests
    for stack in infra state; do
        prepare "$stack"
        dir=$work/$stack
        tofu -chdir="$dir" init -input=false -backend=false -lockfile=readonly
        tofu -chdir="$dir" validate
        if [[ $stack == infra ]]; then
            # Exercise the module with a mock vendor image regardless of the live pin.
            dir=$dir/modules/deployment
            cp tofu/.terraform.lock.hcl "$dir/"
            cp scripts/gitops.py "$dir/bootstrap.py"
            cp nix/infra/tests/aws.tftest.hcl "$dir/"
            tofu -chdir="$dir" init -input=false -backend=false -lockfile=readonly
        else
            cp nix/infra/tests/state.tftest.hcl "$dir/"
        fi
        tofu -chdir="$dir" test
    done
    exit
fi

if [[ $stage != foundation && $action != output ]]; then
    jq -e '(.ami.id | type == "string" and test("^ami-[0-9a-f]{17}$"))
        and (.ami.efi | type == "boolean")' "$contract" >/dev/null ||
        fail "review ami-discover production and commit a regional AMI and its boot mode before compute"
fi
: "${AWS_STATE_BUCKET_NAME:?set AWS_STATE_BUCKET_NAME}"
[[ $AWS_STATE_BUCKET_NAME =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || fail "invalid state bucket"
prepare infra
dir=$work/infra
state_key=$(jq -r .state.key "$contract")
tofu -chdir="$dir" init -input=false -lockfile=readonly \
    -backend-config="bucket=$AWS_STATE_BUCKET_NAME" -backend-config="key=$state_key" \
    -backend-config=region=us-east-2 -backend-config=encrypt=true -backend-config=use_lockfile=true >&2
if [[ $action == output ]]; then
    tofu -chdir="$dir" output -json
    exit
fi

revision=$(git rev-parse HEAD)
if [[ $action == apply && ( $stage == compute || $stage == edge ) ]]; then
    bash scripts/qualified.sh "$revision"
fi
[[ -z ${GITHUB_SHA:-} || $revision == "$GITHUB_SHA" ]] || fail "checkout is not the workflow revision"
mkdir -p "$plan_dir"
cd "$plan_dir"

# Only quarantine may remove the DNS records and public ingress owned by this stack.
# Deny all replacements, including replacement of a retained disk or instance.
summary() {
    tofu -chdir="$dir" show -json "$plan_dir/plan.tfplan" |
        jq -e -L "$root/scripts" --arg revision "$revision" --arg stage "$stage" --arg bucket "$AWS_STATE_BUCKET_NAME" '
          include "infra-matrix-sso";
          if .variables.stage.value != $stage or .variables.state_bucket.value != $bucket
          then error("environment or stage mismatch") else . end |
          matrix_sso_import |
          {revision:$revision,stage:$stage,changes:visible_changes} |
          if any(.changes[]; (.actions|index("delete")) != null and
                ($stage != "quarantine" or .actions != ["delete"] or
                 (.address | test("^module[.]deployment[.](cloudflare_dns_record[.]origin|aws_vpc_security_group_ingress_rule[.](mesh|https))\\[") | not)))
          then error("unapproved deletion or replacement") else . end |
          if $stage!="foundation" and any(.changes[]; .address=="module.deployment.aws_vpc.host" and (.actions|index("create"))!=null)
          then error("apply the foundation with an operator before provisioning compute") else . end |
          if ($stage=="edge" or $stage=="quarantine") and any(.changes[]; .address=="module.deployment.aws_instance.host[0]" and (.actions|index("create"))!=null)
          then error("apply and validate private compute before edge or quarantine") else . end'
}

if [[ $action == plan ]]; then
    : "${EXISTING_GITHUB_OIDC_PROVIDER_ARN:?set EXISTING_GITHUB_OIDC_PROVIDER_ARN}"
    : "${CLOUDFLARE_ZONE_ID:?set CLOUDFLARE_ZONE_ID}"
    tofu -chdir="$dir" plan -input=false -lock-timeout=5m \
        -var="stage=$stage" -var="state_bucket=$AWS_STATE_BUCKET_NAME" \
        -var="oidc_provider_arn=$EXISTING_GITHUB_OIDC_PROVIDER_ARN" \
        -var="cloudflare_zone_id=$CLOUDFLARE_ZONE_ID" -out="$plan_dir/plan.tfplan" >"$work/plan.log"
    summary >summary.json
    sha256sum plan.tfplan summary.json >saved-plan.sha256
    cat summary.json
else
    [[ $(wc -l <saved-plan.sha256) -eq 2 ]] || fail "incomplete plan integrity record"
    sha256sum plan.tfplan summary.json | cmp - saved-plan.sha256 || fail "plan checksum mismatch"
    summary >"$work/current.json"
    cmp summary.json "$work/current.json" || fail "saved plan does not match the current revision and stage"
    # Avoid a partial deployment when an app still needs its secret or registry.
    if [[ ${GITHUB_ACTIONS:-} == true ]]; then
        jq -e 'all(.changes[]; (.address | test("[.]aws_(iam_|secretsmanager_|kms_|ecr_)") | not) or .actions == ["read"])' summary.json >/dev/null ||
            fail "a short-lived operator must provision new IAM, key, secret or registry resources before CI apply"
    fi
    tofu -chdir="$dir" apply -input=false -lock-timeout=5m "$plan_dir/plan.tfplan"
fi
