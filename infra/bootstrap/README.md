# AWS bootstrap (one-time, applied by hand)

Creates what every later demoOTA stack and workflow needs before it can
run: a place for Terraform state, roles that GitHub Actions can assume
without keys, and a cost cap. You apply it once from your machine. CI
never runs it.

demoOTA shares its AWS account with demoKubernetesCluster (region
`eu-north-1`, CLI profile `demo-k8s`). Naming (`demo-ota-*`), the tag
`Project=demoOTA` and roles that trust only this repository keep the two
projects apart.

## What it creates

| Resource | Purpose |
|---|---|
| S3 bucket `demo-ota-tfstate-<account ID>` | Terraform state of this stack (`bootstrap/`) and of later demoOTA stacks. Versioned (old versions expire after 90 days), SSE-S3 encrypted, public access blocked, ACLs off, TLS only. Locking with S3 lock files (`use_lockfile`), no DynamoDB table. `prevent_destroy`. |
| IAM role `demo-ota-plan` | Any branch, pull request or environment of **this repository**. AWS `ReadOnlyAccess`, minus data in other projects: object reads outside `demo-ota-*` buckets, parameters, secrets, log events and DynamoDB items are denied. Its only write is the state lock file (`*.tflock`). Also reads the fleet status (things, shadows, job executions; [docs/fleet-status.md](../../docs/fleet-status.md)). |
| IAM role `demo-ota-apply` | **`main` of this repository only.** `ReadOnlyAccess` (with the same data denies), plus write access to demoOTA resources only (see [Apply role scope](#apply-role-scope)). |
| IAM roles `demo-ota-build`, `demo-ota-build-branch` | **`main`** and **`issue/*` branches** of this repository: start, and tear down, the Yocto builder of their kind ([build.tf](build.tf), see [infra/build](../build/README.md#roles-in-the-bootstrap)). On-demand only (the organization's SCP denies spot), allowed instance types, their own launch template and instance profile, their own `BuildKind` instances, read access to their own outputs prefix. `demo-ota-build` may also write the signed bundles and the build-info files under `builds/<stamp>/<variant>/` (#21, names #41, variants #23, #52, #54); both may publish green's SD card image with Wi-Fi (#45). No cache access. 6 h sessions. |
| IAM role `demo-ota-release` | **`main` of this repository only**: the Release workflow copies a main build to `release/R<x.y.z>/` in the artifacts bucket ([release.tf](release.tf), see [docs/releasing.md](../../docs/releasing.md)). Lists and reads `builds/` and `release/`, reads the bucket's lifecycle rules (the retention), and uploads under `release/` only new objects (`If-None-Match`), each with an Object Lock in governance mode. No delete, no lock bypass, no EC2, no cache. |
| IAM role `demo-ota-fleet` | **`main` of this repository only**: the Rollout workflow rolls a signed bundle out to a thing group as an AWS IoT job, the Rollback workflow sends a rollback job to a thing group or one device ([fleet.tf](fleet.tf), see [docs/rollout.md](../../docs/rollout.md), [docs/rollback.md](../../docs/rollback.md)). Reads the build-info files under `builds/`, creates jobs `demo-ota-rollout-*` and `demo-ota-rollback-*` (tagged) for demoOTA's thing groups and things, reads and cancels them, reads the executions of those jobs on demoOTA's things, and passes `demo-ota-jobs-presign` to AWS IoT only. No S3 writes, no thing or group changes, no job deletion. |
| IAM policy `demo-ota-boundary` | Permissions boundary that every role created by demoOTA stacks must carry. Such a role never gets more than the apply role. |
| AWS Budget `demo-ota-monthly` | demoOTA's monthly **cost cap** (`budget_limit_usd`, see [Cost cap](#cost-cap)). Emails at 50 %, 80 % and 100 % of actual costs and at 100 % of the forecast. At 100 % of actual costs its **budget action** freezes demoOTA. Counts the whole account for now (`budget_filter_by_tag = false`), because the `Project` tag can't be activated (see [Cost allocation tag `Project`](#cost-allocation-tag-project)). |
| IAM policy `demo-ota-budget-freeze` | The deny policy the budget action attaches to `demo-ota-apply`, `demo-ota-build`, `demo-ota-build-branch`, `demo-ota-release` and `demo-ota-fleet` at the cap. |
| IAM role `demo-ota-budget-action` | Assumed by AWS Budgets (this budget only). May attach and detach exactly `demo-ota-budget-freeze`, on exactly those five roles. |
| GitHub OIDC provider | Shared with demoKubernetesCluster: created here or referenced, see below. |

Every resource carries `Project=demoOTA` (plus `ManagedBy`, `Stack`)
through the provider's `default_tags`.

### Role trust

This repository uses GitHub's **immutable OIDC subjects**, so the `sub`
claim contains the numeric owner and repository IDs:

```
repo:CloudConsultancies@255329107/demoOTA@1472192666:ref:refs/heads/main
```

You can check it with
`gh api repos/CloudConsultancies/demoOTA/actions/oidc/customization/sub`.

- `demo-ota-plan` accepts `repo:CloudConsultancies@255329107/demoOTA@1472192666:*`.
- `demo-ota-apply`, `demo-ota-build`, `demo-ota-release` and `demo-ota-fleet` accept exactly
  `...:ref:refs/heads/main`. A job that uses a GitHub environment gets
  an `...:environment:<name>` subject and is refused as well.
- `demo-ota-build-branch` accepts `...:ref:refs/heads/issue/*`. Pull
  requests (`...:ref:refs/pull/N/merge`, also from forks) are refused.

A repository recreated under the same name gets a new ID and is
refused. If the immutable-subject setting is turned off, both roles
fail closed. The IDs are variables (`github_owner_id`,
`github_repository_id`).

### Apply role scope

`demo-ota-apply` (and, through the boundary, every role a demoOTA stack
creates) may:

- do anything on resources whose **name starts with `demo-ota-`**: S3
  buckets, and ARNs of the form `...:<acct>:demo-ota-*`, `.../demo-ota-*`
  or `...:demo-ota-*` (IAM roles, log groups, topics, ...);
- do anything on resources **tagged `Project=demoOTA`** (EC2 instances,
  KMS keys, and other resources that have IDs, not names), except IAM;
- **create** resources only with the tag `Project=demoOTA` in the request;
- manage IAM (roles, policies, instance profiles, and with them
  permission management: attaching and writing policies, policy
  versions, trust policies) **by name only**, on `role/demo-ota-*`,
  `policy/demo-ota-*` and `instance-profile/demo-ota-*`, never through
  the tag. A tag is a weaker guard than a name for permission
  management, and Access Analyzer reports such actions on `*` as
  `IAM_PERMISSIONS_MANAGEMENT_WITH_STAR_IN_RESOURCE` because it ignores
  tag conditions (#101). Every IAM resource of the stacks is named
  `demo-ota-*`; a stack that needs one with another name gets it
  granted here;
- create a security group in a VPC (`ec2:CreateSecurityGroup` on
  `vpc/*`: the default VPC has no `Project` tag; the group itself needs
  it).

It may not:

- change the bootstrap itself: the plan, apply and build roles, the boundary policy, the
  budget, its action (including lifting the freeze), the freeze policy and
  the action's role, the OIDC provider, the state bucket's settings, or the
  `bootstrap/` state (which it cannot read either);
- create a role without the `demo-ota-boundary` boundary, or remove the
  boundary from a role;
- create IAM users, access keys, login profiles or other long-lived
  credentials;
- pass any role other than `demo-ota-*` to a service (`iam:PassRole`),
  or create service-linked roles (a stack that needs one gets it granted
  for that role's ARN here);
- tag a resource of another project into demoOTA (resources that already
  carry a `Project` tag, other projects' named resources, and existing EC2
  resources);
- act in any region other than `eu-north-1` (global services such as IAM,
  STS and Budgets excepted).

Later stacks need more than this in some places. They add that here,
in the bootstrap, so the scope stays reviewable in one place. So far:
the security group in the default VPC (infra/build), reading AWS's
public SSM parameters (`arn:aws:ssm:eu-north-1::parameter/aws/service/*`,
Canonical's AMI IDs), which the data deny below exempts for the plan
and apply roles, and IoT certificates (infra/fleet). Certificates have
IDs, not names, and take no tags, so the scope allows the certificate
actions on every certificate of the account (`cert/*`; among them
`iot:AttachPrincipalPolicy`, the older call fleet provisioning uses to
attach the device policy), and
`iot:RegisterThing` (the fleet's provisioning role runs the provisioning
template with it), `iot:CreateCertificateFromCsr`,
`iot:ListAttachedPolicies` and `iot:DescribeEndpoint` on `*` (IAM gives
them no resource type).
demoKubernetesCluster has no IoT certificates.

Known gap: an **untagged** resource of another project in a service that
has no names in its ARNs and is not covered by the tag denies (for
example a KMS key without a `Project` tag) could be tagged into demoOTA.
demoKubernetesCluster tags its resources with `Project`, which closes
that gap for it.

### Shared GitHub OIDC provider

An AWS account holds only **one** IAM OIDC provider for
`token.actions.githubusercontent.com`. demoOTA and demoKubernetesCluster
both need it, so exactly one bootstrap owns it:

- `create_github_oidc_provider = true` (default): this stack creates it
  and owns it.
- `create_github_oidc_provider = false`: another stack owns it, and this
  stack references it with a data source.

**Owner: demoOTA** (this stack). The account had no GitHub OIDC provider
when checked on 2026-11-27. demoKubernetesCluster's bootstrap
(CloudConsultancies/demoKubernetesCluster#2) references it with a data
source and must not create it. demoOTA's bootstrap has to be applied
first.

Rules for both projects:

- Only the owner's bootstrap creates or deletes the provider. The other
  project only references it.
- When the provider is created here, it has `prevent_destroy`. Destroying
  the owner's bootstrap needs a deliberate handover first: the other
  project imports the provider (`terraform import`) and becomes its owner.
- Each project's roles trust only their own repository, so sharing the
  provider grants no cross-project access.

Find out whether it exists already:

```sh
AWS_PROFILE=demo-k8s aws iam list-open-id-connect-providers
```

## Apply

Prerequisites: Terraform >= 1.10, the AWS CLI with the `demo-k8s`
profile, `gh` logged in, and `jq`.

### First apply: local state, then migrate into the bucket

The state bucket does not exist before the first apply, so that apply
uses local state (`backend_override.tf` replaces the S3 backend). The
state then moves into the bucket.

```sh
cd infra/bootstrap
cp terraform.tfvars.example terraform.tfvars   # git-ignored
# set budget_email (create_github_oidc_provider stays true: demoOTA owns it)
cd ../..

make bootstrap-local     # writes infra/bootstrap/backend_override.tf
make bootstrap-init
make bootstrap-plan
make bootstrap-validate  # IAM Access Analyzer checks the planned policies (read-only)
make bootstrap-apply

make bootstrap-migrate   # removes the override; answer "yes" to copy the state
make bootstrap-plan      # expect: No changes
rm infra/bootstrap/terraform.tfstate infra/bootstrap/terraform.tfstate.backup
```

The state is now at `s3://demo-ota-tfstate-<account ID>/bootstrap/terraform.tfstate`.

`make bootstrap-plan` saves the plan (`infra/bootstrap/tfplan`,
git-ignored), and `make bootstrap-apply` applies exactly that plan
without asking again: the review is the plan output. If anything changed
in between, Terraform refuses the stale plan; run `make bootstrap-plan`
again.

### Later changes

In any checkout: `make bootstrap-init` (once per checkout), then
`make bootstrap-plan`, `make bootstrap-validate` and `make bootstrap-apply`.

`bootstrap-validate` checks every role, inline, boundary and trust
policy in the plan. `terraform validate` only checks the HCL; IAM's rules for
policies are checked only by IAM, so run it whenever a policy changes.

1. An offline check of the resource ARNs, for rules that IAM enforces
   on create but Access Analyzer does not report: a literal service
   (no `arn:aws:*:`), an empty region for IAM, Budgets and S3, and IAM
   ARNs that start with a resource type (`role/`, `policy/`, ...).
2. `aws accessanalyzer validate-policy` (read-only). It fails on ERROR
   and SECURITY_WARNING findings and lists warnings and suggestions.

Even both together are not a guarantee: IAM may reject a policy for a
reason neither reports. If `bootstrap-apply` fails with
`MalformedPolicyDocument`, add the rule to
`scripts/validate-iam-policies.sh`.

Expected findings (accepted, do not fail the check):

- `SPECIFIC_GITHUB_REPO_AND_BRANCH_RECOMMENDED` (WARNING) on the
  `demo-ota-plan` trust: deliberate. The plan role serves every branch,
  and it is read-only and bound to this repository's IDs.
- `SPECIFIC_GITHUB_REPO_AND_BRANCH_RECOMMENDED` (WARNING) on the
  `demo-ota-build-branch` trust: deliberate. Branch builds serve every
  `issue/*` branch. The wildcard covers branch names only, never pull
  requests or forks (`ref:refs/pull/N/merge`). Only people with push
  access can create those branches, and the role can launch only the
  branch builder, whose cache access is read only.
- `ALLOW_NOTACTION_WITH_UNSUPPORTED_TAG_CONDITION_KEY_FOR_SERVICE`
  (SUGGESTION) on the apply and boundary policies: the by-tag statement
  allows only actions that support `aws:ResourceTag`; the others are not
  granted by it. That fails closed, which is intended.
- `CONFIRM_AUDIENCE_CLAIM_TYPE` (SUGGESTION) on every GitHub trust: a reminder
  that `aud` is single-valued. The trust already uses a plain
  `StringEquals`, without `ForAnyValue`/`ForAllValues`.

The Makefile sets `AWS_PROFILE=demo-k8s` (override with
`BOOTSTRAP_PROFILE=...`) and derives the bucket name from the account ID
(override with `TFSTATE_BUCKET=...`).

## GitHub repository variables

The workflows read the role ARNs and the bucket name from repository
variables. None of them is secret. To set them all from the outputs:

```sh
make bootstrap-github-vars
```

It reads the outputs from the S3 state (with the `demo-k8s` profile),
runs `gh variable set NAME --body VALUE` for each one in this
repository, and lists the result. Run it again after a change to the
outputs; existing variables are overwritten.

You can also set them by hand under *Settings → Secrets and variables →
Actions → Variables*. Show the values with `make bootstrap-outputs`.

| Variable | Value |
|---|---|
| `AWS_REGION` | `eu-north-1` |
| `AWS_PLAN_ROLE_ARN` | `arn:aws:iam::<acct>:role/demo-ota-plan` |
| `AWS_APPLY_ROLE_ARN` | `arn:aws:iam::<acct>:role/demo-ota-apply` |
| `AWS_TFSTATE_BUCKET` | `demo-ota-tfstate-<acct>` |
| `AWS_BOUNDARY_POLICY` | `arn:aws:iam::<acct>:policy/demo-ota-boundary` |
| `AWS_BUILD_ROLE_ARN` | `arn:aws:iam::<acct>:role/demo-ota-build` |
| `AWS_BUILD_BRANCH_ROLE_ARN` | `arn:aws:iam::<acct>:role/demo-ota-build-branch` |
| `AWS_RELEASE_ROLE_ARN` | `arn:aws:iam::<acct>:role/demo-ota-release` |
| `AWS_FLEET_ROLE_ARN` | `arn:aws:iam::<acct>:role/demo-ota-fleet` |

## Cost cap

demoOTA's monthly cap is **`budget_limit_usd` = $70** (decided in #35).
This is the only place the amount is written; other docs and cost
sections refer to `budget_limit_usd`. To change it, change the default in
[variables.tf](variables.tf) and this line, then apply the bootstrap.

### Cost safety nets in place

1. **The budget `demo-ota-monthly` (Terraform, this stack).** Emails at
   50 % and 80 % of actual costs and at 100 % of the forecast. At 100 % of
   actual costs its budget action **freezes demoOTA** (below), automatically.
2. **No account spend limit.** The account had one by hand (AWS
   "Projects" setup, *Billing and Cost Management → Budgets →
   projectDemoK8S monthly spend limit*, $100 per month), and it was
   **switched off** on 2026-12-01 (#35). Its early controls act on AWS's
   estimate, not on actual spend: about 7 days before the estimated limit
   date, *Stop new resource launches* puts an AWS-managed SCP on the
   account that denies `ec2:RunInstances` and other creates for both
   projects. A builder pushes the estimate far above the limit, and it
   stays there: $0.96 of actual spend after one build day was estimated at
   about $776 even with nothing running, and launches were blocked. AWS
   then allowed the limit only to be raised above $500 or switched off.
   So `demo-ota-monthly` is the only cost control in the account. It
   counts the whole account but freezes only demoOTA:
   demoKubernetesCluster's spending has no cap until that project sets
   its own. See
   [Create a spend limit](https://docs.aws.amazon.com/accounts/latest/reference/create-spend-limit.html)
   before turning one on again.
3. **Builders stop themselves** after 5 h, and CI tears each one down
   after its build ([infra/build](../build/README.md)).
4. **Teardown after each demo.** Cloud resources exist only for a demo
   run and are destroyed afterwards (see `.claude/CLAUDE.md`, "Cheap and
   ephemeral"). Each PR that adds resources states their cost and checks
   that a `make` teardown target removes them.

### What the budget counts

- **The whole account** for now (`budget_filter_by_tag = false`):
  demoKubernetesCluster's costs count towards demoOTA's cap too, so the
  freeze can come early. It still touches only demoOTA's roles. Once
  `Project` is an active cost allocation tag (next section), set
  `budget_filter_by_tag = true` in `terraform.tfvars` and apply.
  Changing the flag **replaces** the budget and its action: the AWS
  provider doesn't remove a dropped `cost_filter` in place (aws v6.74),
  so a `terraform_data` holding the flag triggers the replacement. Lift
  any freeze (`make budget-reset`) before changing it.
- **Usage before credits.** Credits and refunds are left out, so the cap
  counts usage while the account still has credits (which otherwise
  cancel the costs out and show $0).
- **With a delay.** Cost data arrives hours late, so the cap stops
  *further* spending, not the last few hours of it.

### The freeze

The budget action attaches the managed policy `demo-ota-budget-freeze` to
`demo-ota-apply`, `demo-ota-build`, `demo-ota-build-branch`,
`demo-ota-release` and `demo-ota-fleet`. The role
`demo-ota-budget-action` does it on behalf of AWS Budgets; it may attach
and detach only that policy, only on those roles. The policy denies
everything except:

- reads (`Describe*`, `Get*`, `List*`) and deletes (`Delete*`) in the
  services demoOTA uses (`s3`, `iam`, `sts`, `budgets`, `ce` and
  `named_services`). Combinations without any action (such as
  `sts:List*`) are left out (`freeze_no_such_actions` in
  [budget.tf](budget.tf)); `make bootstrap-validate` reports a new one
  as `INVALID_ACTION`;
- teardown actions: `ec2:TerminateInstances`, `ec2:Revoke*`,
  `ec2:Detach*`, `ec2:Disassociate*`, `iam:Detach*`, `iam:Remove*`;
- anything on the Terraform state objects (`demo-ota-tfstate-<acct>/*`),
  so a destroy can record what it removed.

So no builder and no new resource starts, while `make build-host-down`
and `terraform destroy` still work. `demo-ota-plan` is read-only anyway
and isn't frozen.

What the freeze doesn't do:

- **Stop a running builder.** The budget's EC2 stop action needs instance
  IDs fixed in advance, and builders are created per build. A running
  builder ends at its 5 h limit or at the CI teardown (at most a few
  dollars, see [infra/build](../build/README.md#cost)).
- **Freeze roles that demoOTA stacks create** under the boundary (for
  example the builder host roles `demo-ota-build-host*`). Only a running
  builder holds them, and they can't start builders themselves.

### Lifting the freeze

CI can't lift it (`DenyChangingBootstrap` covers the budget action). The
maintainer does, with the bootstrap profile:

```sh
make budget-status   # read-only: limit, actual and forecast spend, action status
make budget-reset    # reverse the action: Budgets detaches the deny policy
```

`budget-reset` does nothing while the action is in `STANDBY` (no freeze
in effect). Lift the freeze when the reason is gone:

- **After raising the cap:** change `budget_limit_usd` (default and the
  amount above), `make bootstrap-plan`, `bootstrap-validate`,
  `bootstrap-apply`, then `make budget-reset`.
- **In a new month:** the budget's spend starts at zero again. Check with
  `make budget-status`; if the action isn't back in `STANDBY`, run
  `make budget-reset`.

## Cost allocation tag `Project`

With `budget_filter_by_tag = true` the budget filters on
`Project=demoOTA`, and Cost Explorer could split costs per project by the
same tag. AWS counts a tag only once it is **activated as a cost
allocation tag**.

**The tag can't be activated from this account** (checked again on
2026-12-01, after the move to the paid plan):

- The account is a **member account** of an AWS Organization. Only the
  management account can activate cost allocation tags; from the member
  account, `aws ce list-cost-allocation-tags` fails with
  `AccessDeniedException: Linked account doesn't have access to cost
  allocation tags.`
- The management account belongs to the AWS "Projects" setup, and we
  have no sign-in to it.

#10 (activate the tag) was closed as not planned; #35 replaced it with
the account-wide budget above. Until the tag is active, the budget counts
the whole account.

### If the management account becomes reachable

Neither `make` nor this stack activates the tag: a tag can be activated
only after it has appeared on a billed resource (the demo's resources
already carry it). In the **management account** (the `demo-k8s` profile
is the member account and gets `AccessDeniedException`):

- Console: *Billing and Cost Management → Cost allocation tags →
  User-defined*, select `Project`, *Activate*. Or:
- CLI: `aws ce update-cost-allocation-tags-status
  --cost-allocation-tags-status TagKey=Project,Status=Active`, with a
  profile for the management account.

The key `Project` is shared: demoKubernetesCluster uses it too (with its
own value), so a single activation serves both projects. Activation
works going forward: costs from before it are not tagged. Once Cost
Explorer shows costs for `Project=demoOTA`, set `budget_filter_by_tag =
true` and apply the bootstrap.

## Verify

The workflow [Verify AWS OIDC](../../.github/workflows/verify-aws-oidc.yml)
(`workflow_dispatch`) assumes the roles and runs `make aws-identity`
(`aws sts get-caller-identity`). GitHub can start a `workflow_dispatch`
workflow only once it is on the default branch, so run it after the
merge:

```sh
gh workflow run verify-aws-oidc.yml --ref main          # plan allowed, apply allowed
gh workflow run verify-aws-oidc.yml --ref <any-branch>  # plan allowed, apply refused
gh run list --workflow verify-aws-oidc.yml
```

The branch run passes only if `demo-ota-apply` is **refused**. It first
checks that `AWS_APPLY_ROLE_ARN` is set, so a missing variable is not
mistaken for a refusal.

## Teardown

There is no `make` target. This stack is the permanent base of the demo
and costs effectively nothing (see the cost impact in the PR of #3).
The state bucket (and the OIDC provider, if created here) have
`prevent_destroy`. To remove the bootstrap anyway:

1. Destroy every other demoOTA stack first; their state is in the bucket.
2. If this stack owns the OIDC provider, hand it over to
   demoKubernetesCluster first (see above).
3. Remove `prevent_destroy`, empty the versioned bucket, and run
   `terraform destroy` with local state.
