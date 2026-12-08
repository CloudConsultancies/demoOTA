# ---------------------------------------------------------------------------
# Pre-provisioning hook: the allow-list of the provisioning template.
#
# fleet/devices.txt lists the allowed serial numbers with their role.
# Terraform checks the file and passes it to the Lambda as JSON (DEVICES),
# so a change to the list is an apply like any other. The hook allows
# RegisterThing only for a listed serial number with the claim
# certificate, passes the role to the template and revokes the older
# certificates of a thing that provisions again (hook/hook.py).
# ---------------------------------------------------------------------------
locals {
  hook_name = "${var.name_prefix}-provisioning-hook"

  # One device per line: <serial number> <role>; # starts a comment
  device_lines = compact([
    for line in split("\n", file("${local.fleet_dir}/devices.txt")) :
    trimspace(replace(line, "/#.*$/", ""))
  ])
  device_entries = [
    for line in local.device_lines : {
      line   = line
      fields = split(" ", replace(line, "/\\s+/", " "))
    }
  ]
  devices_invalid = [
    for e in local.device_entries : e.line
    if length(e.fields) != 2
    || !can(regex("^[0-9a-f]{16}$", e.fields[0]))
    || !contains(local.roles, try(e.fields[1], ""))
  ]
  device_serials = [for e in local.device_entries : e.fields[0]]
  # serial number -> role; checked by the preconditions below
  devices = { for e in local.device_entries : e.fields[0] => try(e.fields[1], "")... }
}

data "archive_file" "hook" {
  type        = "zip"
  source_file = "${path.module}/hook/hook.py"
  output_path = "${path.module}/.build/hook.zip"
}

resource "aws_cloudwatch_log_group" "hook" {
  name              = "/aws/lambda/${local.hook_name}"
  retention_in_days = var.hook_log_retention_days
}

data "aws_iam_policy_document" "lambda_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "hook" {
  statement {
    sid       = "WriteOwnLog"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.hook.arn}:*"]
  }

  # Older certificates of a thing that provisions again
  statement {
    sid = "RevokeOlderCertificates"
    actions = [
      "iot:ListThingPrincipals",
      "iot:UpdateCertificate",
      "iot:DetachThingPrincipal",
    ]
    resources = [
      "${local.iot_arn}:thing/${local.thing_prefix}*",
      "${local.iot_arn}:cert/*",
    ]
  }
}

resource "aws_iam_role" "hook" {
  name                 = local.hook_name
  description          = "Pre-provisioning hook of ${local.template_name}: allow-list, revokes older device certificates"
  assume_role_policy   = data.aws_iam_policy_document.lambda_trust.json
  permissions_boundary = local.boundary_arn
}

resource "aws_iam_role_policy" "hook" {
  name   = "${local.hook_name}-scope"
  role   = aws_iam_role.hook.id
  policy = data.aws_iam_policy_document.hook.json
}

resource "aws_lambda_function" "hook" {
  function_name    = local.hook_name
  description      = "Allow-list of ${local.template_name} (fleet/devices.txt)"
  role             = aws_iam_role.hook.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "hook.handler"
  filename         = data.archive_file.hook.output_path
  source_code_hash = data.archive_file.hook.output_base64sha256
  # Lambda's CPU share grows with the memory: at 128 MB loading boto3 and
  # the IoT client did not fit into AWS IoT's 5 seconds (#72)
  memory_size = 256
  # AWS IoT waits 5 seconds for the hook
  timeout = 5

  environment {
    variables = {
      # Lambda environment variables hold 4 KB in all: about 100 devices
      DEVICES              = jsonencode({ for serial, roles in local.devices : serial => roles[0] })
      THING_PREFIX         = local.thing_prefix
      CLAIM_CERTIFICATE_ID = aws_iot_certificate.claim.id
    }
  }

  lifecycle {
    precondition {
      condition     = length(local.devices_invalid) == 0
      error_message = "fleet/devices.txt: each line must be '<serial number> <role>' with a 16-digit lowercase hex serial number and a role of ${join(" or ", local.roles)}. Invalid: ${join("; ", local.devices_invalid)}"
    }
    precondition {
      condition     = length(distinct(local.device_serials)) == length(local.device_serials)
      error_message = "fleet/devices.txt lists a serial number more than once."
    }
  }

  depends_on = [aws_cloudwatch_log_group.hook, aws_iam_role_policy.hook]
}

# AWS IoT may call the hook only for this template
resource "aws_lambda_permission" "hook" {
  statement_id   = "AllowIotProvisioningTemplate"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.hook.function_name
  principal      = "iot.amazonaws.com"
  source_arn     = "${local.iot_arn}:provisioningtemplate/${local.template_name}"
  source_account = local.account_id
}
