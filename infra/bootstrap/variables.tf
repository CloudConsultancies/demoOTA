variable "region" {
  description = "AWS region of the demo (shared with demoKubernetesCluster)"
  type        = string
  default     = "eu-north-1"
}

variable "name_prefix" {
  description = "Prefix of every demoOTA resource name; the apply role is scoped to it"
  type        = string
  default     = "demo-ota"
}

variable "project_tag" {
  description = "Value of the Project tag on every demoOTA resource"
  type        = string
  default     = "demoOTA"
}

variable "github_owner" {
  description = "GitHub owner (organisation) of this repository"
  type        = string
  default     = "CloudConsultancies"
}

variable "github_owner_id" {
  description = "Numeric ID of the GitHub owner (gh api repos/OWNER/REPO -q .owner.id)"
  type        = string
  default     = "255329107"

  validation {
    condition     = can(regex("^[0-9]+$", var.github_owner_id))
    error_message = "github_owner_id must be numeric."
  }
}

variable "github_repository" {
  description = "Name of this repository (without the owner)"
  type        = string
  default     = "demoOTA"
}

variable "github_repository_id" {
  description = "Numeric ID of this repository (gh api repos/OWNER/REPO -q .id)"
  type        = string
  default     = "1472192666"

  validation {
    condition     = can(regex("^[0-9]+$", var.github_repository_id))
    error_message = "github_repository_id must be numeric, not owner/name."
  }
}

variable "named_services" {
  description = <<-EOT
    Regional services whose demo-ota-* named resources the apply role
    manages by name. S3 buckets, IAM (roles, policies, instance profiles)
    and Budgets are always included (roles.tf). IAM does not accept a
    wildcard service in a resource ARN, so add a service here when a stack
    starts using one whose resources have names.
  EOT
  type        = list(string)
  default = [
    "logs", "sns", "sqs", "events", "cloudwatch", "iot", "ssm",
    "secretsmanager", "kms", "dynamodb", "lambda", "ecr", "ec2",
  ]

  validation {
    condition = alltrue([
      for s in var.named_services :
      can(regex("^[a-z0-9-]+$", s)) && !contains(["iam", "budgets", "s3"], s)
    ])
    error_message = "named_services must be plain regional service prefixes such as \"logs\" (no wildcards; iam, budgets and s3 are handled in roles.tf)."
  }
}

variable "create_github_oidc_provider" {
  description = <<-EOT
    true: this stack creates the account's GitHub OIDC provider and owns it.
    false: an existing provider (created by another stack) is referenced
    with a data source.
    An account can hold only one provider for token.actions.githubusercontent.com.
    demoOTA owns it in the shared account (none existed on 2026-11-27);
    demoKubernetesCluster references it.
  EOT
  type        = bool
  default     = true
}

variable "build_instance_types" {
  description = <<-EOT
    Instance types the build roles may launch (on-demand: the AWS
    Organization's SCP denied spot, #30). One size (4xlarge, 16 vCPUs),
    several families in case one is short of capacity; all offered in
    eu-north-1. The account's on-demand vCPU quota (L-1216C47A, shared
    with demoKubernetesCluster) is 24, so one builder fits at a time and
    leaves 8 vCPUs for demoKubernetesCluster.
    infra/build's default type must be one of them.
  EOT
  type        = list(string)
  default     = ["c6i.4xlarge", "c7i.4xlarge", "c7a.4xlarge"]
}

variable "ubuntu_ami_owner" {
  description = <<-EOT
    AWS account of Canonical, owner of the Ubuntu AMIs the builders boot
    from. The build roles check it as aws:ResourceAccount of the image:
    EC2 reports Canonical's public AMIs with ec2:Owner "amazon" (verified
    provider), not with this account ID (#33).
  EOT
  type        = string
  default     = "099720109477"
}

variable "budget_limit_usd" {
  description = <<-EOT
    demoOTA's monthly cost cap in USD. Alerts at 50 % and 80 %; at 100 %
    of actual costs the budget action freezes demoOTA's CI roles
    (budget.tf). The amount is stated in README.md; refer to this
    variable elsewhere.
  EOT
  type        = number
  default     = 70

  validation {
    condition     = var.budget_limit_usd > 0
    error_message = "budget_limit_usd must be a positive amount."
  }
}

variable "budget_filter_by_tag" {
  description = <<-EOT
    true: the budget counts only costs tagged Project=demoOTA. Needs
    Project to be an active cost allocation tag, which only the
    Organization's management account can do (README.md); before that
    the budget sees $0 and the cap never fires.
    false: the budget counts the whole account's costs
    (demoKubernetesCluster's too); the action still touches only
    demoOTA's roles.
  EOT
  type        = bool
  default     = false
}

variable "budget_email" {
  description = "Address that receives the budget alerts. Set it in terraform.tfvars (git-ignored), never commit it."
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+$", var.budget_email))
    error_message = "budget_email must be an email address."
  }
}
