# The one-time import may adopt metadata and extend the existing TLS-only
# runtime grant. Reject any other write before saving or applying that plan.
def canonical_policy:
  .Statement |= (map((.Action, .Resource) |= (if type == "array" then sort else . end)) | sort);

def runtime_grant:
  .Effect == "Allow" and
  .Action == ["secretsmanager:DescribeSecret", "secretsmanager:GetSecretValue"] and
  .Condition == {"Bool":{"aws:SecureTransport":"true"}} and (.Resource | type == "array");

def only_add_reader($arn):
  (.before.policy | fromjson | canonical_policy) as $old |
  (.after.policy | fromjson | canonical_policy) as $new |
  (.actions == ["update"] or .actions == ["no-op"]) and
  (.before.name == "lucidity-runtime" and .before.role == "lucidity-production-nixos-host") and
  ((.before | del(.policy)) == (.after | del(.policy))) and
  ([$old.Statement[] | select(runtime_grant)] | length == 1) and
  (($old | (.Statement[] | select(runtime_grant) | .Resource) |= (. + [$arn] | unique)
         | canonical_policy) == $new);

# Import does not populate provider-only deletion/replica defaults. The
# staged secret already has the environment and project tags. Allow only
# the missing management tag and these two exact defaults, together.
def staged_metadata:
  .actions == ["update"] and
  .after_unknown == {} and
  .before.tags_all == {"Environment":"production","Project":"lucidity"} and
  .before.recovery_window_in_days == null and
  .before.force_overwrite_replica_secret == null and
  (.before | .tags_all.ManagedBy = "OpenTofu" |
    .recovery_window_in_days = 30 | .force_overwrite_replica_secret = false) == .after;

def matrix_sso_import:
  "module.deployment.aws_secretsmanager_secret.runtime[\"matrix-sso\"]" as $secret |
  "module.deployment.aws_iam_role_policy.host" as $host |
  [.resource_changes[]? | select(.change.importing != null)] as $imports |
  if ($imports | length) == 0 then .
  elif (try (
    $imports[0].change.importing.id as $arn |
    .variables.stage.value == "edge" and
    ($imports | length == 1) and $imports[0].address == $secret and
    ($arn | test("^arn:aws:secretsmanager:us-east-2:[0-9]{12}:secret:lucidity/production/matrix-sso-[a-zA-Z0-9]{6}$")) and
    $imports[0].change.after.arn == $arn and
    $imports[0].change.after.name == "lucidity/production/matrix-sso" and
    ($imports[0].change | .actions == ["no-op"] or staged_metadata) and
    any(.resource_changes[]; .address == $host and (.change | only_add_reader($arn))) and
    all(.resource_changes[]; .address == $host or .change.importing != null or .change.actions == ["no-op"] or
        (.mode == "data" and .change.actions == ["read"]))
  ) catch false) then .
  else error("Matrix SSO adoption requires approved metadata and only its exact host runtime grant") end;

def visible_changes:
  [.resource_changes[]? | select(.change.actions != ["no-op"] or .change.importing != null) |
    {address, actions:(if .change.importing != null then ["import"] + (.change.actions - ["no-op"]) else .change.actions end)}];
