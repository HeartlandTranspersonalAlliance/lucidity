# Matrix board reader federation

This standalone review example is outside Lucidity's deployment stacks. It has no backend configuration, AWS provider, service account key, Workspace role assignment or group edits. The federation provider defaults to disabled. Leave it disabled for review.

## Trust boundary

Google's setup guide calls for a billing-enabled project and Service Usage. This draft does not link billing or create a project. The example enables the [four federation APIs](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-other-clouds) and the [Admin SDK Directory API](https://developers.google.com/workspace/admin/directory/reference/rest). Removing the module leaves these APIs enabled.

| Input | Source for a future approved deployment |
| --- | --- |
| `project_id` | Reviewed Google Cloud project ID |
| `aws_account_id` | Twelve-digit account owning the host |
| `aws_role_id` | Current 21-character IAM RoleId for `lucidity-production-nixos-host` |
| `aws_instance_id` | Active Lucidity EC2 instance in Ohio (`us-east-2`) |

The [deployment](../../../tofu/modules/deployment/main.tf) defines the [EC2 role](../../../tofu/modules/deployment/host.tf) and [instance profile](../../../tofu/modules/deployment/compute.tf). Verify the instance's region separately. AWS STS identity does not attest region. The condition compares account, complete assumed-role ARN and [role ID plus EC2 session ID](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_variables.html) by equality. Longer role names, other sessions and a recreated role fail the check. A replacement instance requires a new review.

Only that exact subject receives `roles/iam.workloadIdentityUser` on the reader. Keep this [pool dedicated to one provider](https://docs.cloud.google.com/iam/docs/best-practices-for-using-workload-identity-federation). Any process that can use the host's instance credentials can present the same identity. Review host access to instance metadata before enabling federation.

## Separate approvals

1. A Workspace administrator would separately assign [Groups Reader directly to the service account](https://developers.google.com/workspace/admin/directory/v1/guides/manage-roles) using its unique ID in the one Workspace organization shared by all three domains. This role can read other groups too. [Role conditions](https://developers.google.com/workspace/admin/directory/reference/rest/v1/roleAssignments) cannot limit this reader to the board group. Do not add it to a board group or enable domain-wide delegation.
2. A future host integration would use the provider name and reader email with [AWS federation and IMDSv2](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-other-clouds) (`--aws --enable-imdsv2`). Request only `https://www.googleapis.com/auth/admin.directory.group.member.readonly`. Pin the immutable ID of the approved board group and paginate [direct memberships](https://developers.google.com/workspace/admin/directory/reference/rest/v1/members/list). The client scope and group allowlist do not restrict other callers able to impersonate the reader.
3. Enabling `enable_federation` requires separate review. Verify an authorized read and rejection of other identities before any Matrix privileges depend on it. Disabling the provider blocks new exchanges. Previously issued short-lived tokens can remain valid until expiry.

## Review checks

Run in this directory with OpenTofu 1.13.14. Initialization downloads the pinned provider. Validation and both mock plans use synthetic inputs without a backend or cloud credentials.

```sh
tofu fmt -check
tofu init -backend=false -input=false -lockfile=readonly
tofu validate
tofu test
```

These tests check rendered trust settings and input validation. They cannot verify Google's live condition evaluation, actual AWS identity or Workspace permissions.
