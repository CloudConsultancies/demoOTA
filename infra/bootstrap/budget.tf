# ---------------------------------------------------------------------------
# Cost cap (#35): a monthly budget of budget_limit_usd with email alerts,
# and a budget action that freezes demoOTA when actual costs reach it.
#
# What the budget measures: the whole account by default
# (budget_filter_by_tag = false), because the Project tag can't be
# activated as a cost allocation tag from this member account (README.md).
# demoKubernetesCluster's costs then count too, but the action touches
# only demoOTA's roles. Credits and refunds are left out, so the cap
# counts usage even while credits pay for it.
#
# The freeze: at 100 % of actual costs, Budgets attaches the managed
# policy demo-ota-budget-freeze to the build and apply roles. It denies
# everything except reads, deletes and terminating instances, so no
# builder or new resource starts, while CI and terraform destroy can
# still tear down. Running builders are not stopped (the budget's EC2
# stop action needs fixed instance IDs); they end at their 5 h limit or
# at the CI teardown. Lifting the freeze: make budget-reset (README.md).
# ---------------------------------------------------------------------------
locals {
  budget_name = "${var.name_prefix}-monthly"

  freeze_policy_name     = "${var.name_prefix}-budget-freeze"
  freeze_policy_arn      = "arn:aws:iam::${local.account_id}:policy/${local.freeze_policy_name}"
  budget_action_role     = "${var.name_prefix}-budget-action"
  budget_action_role_arn = "arn:aws:iam::${local.account_id}:role/${local.budget_action_role}"
  # Budget actions are sub-resources of the budget: budget/<name>/action/<id>
  budget_actions_arn = "arn:aws:budgets::${local.account_id}:budget/${local.budget_name}/action/*"

  # Roles the freeze is attached to: everything that can start demoOTA
  # resources or spend (rollout jobs, bundle downloads) from CI. The plan role is read-only and stays as it is.
  frozen_roles = concat([local.apply_role_name, local.release_role_name, local.fleet_role_name], [for k in local.build_kinds : k.role_name])

  # Services whose reads and deletes stay allowed while frozen: those
  # demoOTA uses (var.named_services) plus the global ones
  freeze_services = distinct(concat(["s3", "iam", "sts", "budgets", "ce"], var.named_services))
  freeze_verbs    = ["Describe", "Get", "List", "Delete"]
  # Combinations without any action: IAM Access Analyzer reports them as
  # INVALID_ACTION (make bootstrap-validate). Add one here when a new
  # service in named_services lacks a verb.
  freeze_no_such_actions = [
    "sts:Describe", "sts:List", "sts:Delete", "iam:Describe", "budgets:Get",
    "sqs:Describe", "sns:Describe", "lambda:Describe",
  ]
  freeze_allowed = [
    for pair in setproduct(local.freeze_services, local.freeze_verbs) :
    "${pair[0]}:${pair[1]}*" if !contains(local.freeze_no_such_actions, "${pair[0]}:${pair[1]}")
  ]
}

# The AWS provider doesn't remove a cost_filter that the configuration
# drops (aws v6.74: no diff), so turning the tag filter off would leave it
# in place and the budget at $0. A change of budget_filter_by_tag replaces
# the budget instead (and its action, which AWS deletes with the budget).
resource "terraform_data" "budget_filter" {
  input = var.budget_filter_by_tag
}

resource "aws_budgets_budget" "demo" {
  name         = local.budget_name
  budget_type  = "COST"
  limit_amount = tostring(var.budget_limit_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # Usage, not what is left to pay after credits
  cost_types {
    include_credit = false
    include_refund = false
  }

  dynamic "cost_filter" {
    for_each = var.budget_filter_by_tag ? [1] : []
    content {
      name = "TagKeyValue"
      # Cost Explorer's tag filter format: user:<key>$<value>
      values = [format("user:Project$%s", var.project_tag)]
    }
  }

  # Early warnings by email; reaching 100 % of actual costs also runs the
  # budget action below, which emails as well
  dynamic "notification" {
    for_each = [
      { type = "ACTUAL", threshold = 50 },
      { type = "ACTUAL", threshold = 80 },
      { type = "ACTUAL", threshold = 100 },
      { type = "FORECASTED", threshold = 100 },
    ]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value.threshold
      threshold_type             = "PERCENTAGE"
      notification_type          = notification.value.type
      subscriber_email_addresses = [var.budget_email]
    }
  }

  lifecycle {
    replace_triggered_by = [terraform_data.budget_filter]
  }
}

# --- The freeze policy -----------------------------------------------------

data "aws_iam_policy_document" "budget_freeze" {
  statement {
    sid    = "FreezeDemoOta"
    effect = "Deny"
    not_actions = concat(
      local.freeze_allowed,
      [
        # Teardown of running builders and of Terraform-managed resources
        "ec2:TerminateInstances",
        "ec2:Revoke*",
        "ec2:Detach*",
        "ec2:Disassociate*",
        "iam:Detach*",
        "iam:Remove*",
      ],
    )
    # Terraform state stays writable (state and lock files), so a destroy
    # can record what it removed. The bootstrap's own state stays denied
    # by the roles' inline policies.
    not_resources = ["${local.state_bucket_arn}/*"]
  }
}

resource "aws_iam_policy" "budget_freeze" {
  name        = local.freeze_policy_name
  description = "Attached by the budget ${local.budget_name} when demoOTA reaches budget_limit_usd: no new resources, teardown still allowed"
  policy      = data.aws_iam_policy_document.budget_freeze.json
}

# --- Execution role of the budget action -----------------------------------

data "aws_iam_policy_document" "trust_budget_action" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com"]
    }
    # Only this account's demoOTA budget (confused deputy). Budgets checks
    # the role while it creates the action, before the action has an ID,
    # so the budget's own ARN is allowed as well as its actions.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values = [
        "arn:aws:budgets::${local.account_id}:budget/${local.budget_name}",
        "arn:aws:budgets::${local.account_id}:budget/${local.budget_name}/*",
      ]
    }
  }
}

# Attach and detach exactly the freeze policy, on exactly the frozen roles
data "aws_iam_policy_document" "budget_action" {
  statement {
    sid       = "AttachFreezeToDemoRoles"
    actions   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
    resources = [for r in local.frozen_roles : "arn:aws:iam::${local.account_id}:role/${r}"]
    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values   = [local.freeze_policy_arn]
    }
  }
}

resource "aws_iam_role" "budget_action" {
  name                 = local.budget_action_role
  description          = "Assumed by AWS Budgets: attaches ${local.freeze_policy_name} to demoOTA's CI roles when the budget is reached"
  assume_role_policy   = data.aws_iam_policy_document.trust_budget_action.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "budget_action" {
  name   = "${local.budget_action_role}-scope"
  role   = aws_iam_role.budget_action.id
  policy = data.aws_iam_policy_document.budget_action.json
}

# --- The budget action -----------------------------------------------------

resource "aws_budgets_budget_action" "freeze" {
  budget_name        = aws_budgets_budget.demo.name
  action_type        = "APPLY_IAM_POLICY"
  approval_model     = "AUTOMATIC"
  notification_type  = "ACTUAL"
  execution_role_arn = aws_iam_role.budget_action.arn

  action_threshold {
    action_threshold_type  = "PERCENTAGE"
    action_threshold_value = 100
  }

  definition {
    iam_action_definition {
      policy_arn = aws_iam_policy.budget_freeze.arn
      roles      = local.frozen_roles
    }
  }

  subscriber {
    address           = var.budget_email
    subscription_type = "EMAIL"
  }

  # The roles must exist and the execution role must hold its permissions
  depends_on = [
    aws_iam_role.apply,
    aws_iam_role.build,
    aws_iam_role.release,
    aws_iam_role.fleet,
    aws_iam_role_policy.budget_action,
  ]

  lifecycle {
    replace_triggered_by = [terraform_data.budget_filter]
  }
}
