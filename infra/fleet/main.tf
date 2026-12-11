# ---------------------------------------------------------------------------
# Fleet backend of demoOTA: AWS IoT Core (decided in #69).
#
#   thing groups      demo-ota-fleet (every device), plus one role group:
#                     demo-ota-canary or demo-ota-regular
#   device policy     a device's own client ID, jobs topics and shadow
#   claim policy      fleet provisioning of this template only
#   claim certificate registered from fleet/claim.csr (no key in the state)
#   template          fleet provisioning by claim, with the
#                     pre-provisioning hook (hook.tf) as allow-list
#   jobs role         IoT Jobs pre-signs URLs for released bundles
#
# Things and device certificates are not in this state: devices create
# them through fleet provisioning. make fleet-destroy removes them before
# terraform destroy (README.md).
# ---------------------------------------------------------------------------
data "aws_caller_identity" "current" {}

data "aws_iot_endpoint" "data" {
  endpoint_type = "iot:Data-ATS"
}

locals {
  account_id   = data.aws_caller_identity.current.account_id
  iot_arn      = "arn:aws:iot:${var.region}:${local.account_id}"
  boundary_arn = "arn:aws:iam::${local.account_id}:policy/${var.name_prefix}-boundary"
  fleet_dir    = "${path.module}/../../fleet"

  # Things are named <prefix>-<serial number>: names keep them inside the
  # roles' name-prefix scope (things take no tags). The MQTT client ID of
  # a device is its thing name.
  thing_prefix = "${var.name_prefix}-"
  # Template name; also part of the claim policy's topics and the hook's
  # permission
  template_name = "${var.name_prefix}-claim"

  thing_groups = {
    fleet   = "Every demoOTA device"
    canary  = "Canaries: a rollout reaches them first, the rest of the fleet only after they succeed"
    regular = "Every demoOTA device that is not a canary"
  }
  # Roles in fleet/devices.txt: a role group each
  roles = ["canary", "regular"]

  # Placeholder of IoT policy variables: Terraform would read ${...}
  thing_name = "$${iot:Connection.Thing.ThingName}"
}

# --- Thing groups ----------------------------------------------------------

resource "aws_iot_thing_group" "this" {
  for_each = local.thing_groups

  name = "${var.name_prefix}-${each.key}"
  properties {
    description = each.value
  }
}

# --- Device policy ---------------------------------------------------------

# A device may act only as its own thing: its client ID is its thing name,
# and its certificate must be attached to that thing.
data "aws_iam_policy_document" "device" {
  statement {
    sid       = "ConnectAsOwnThing"
    actions   = ["iot:Connect"]
    resources = ["${local.iot_arn}:client/${local.thing_name}"]
    condition {
      test     = "Bool"
      variable = "iot:Connection.Thing.IsAttached"
      values   = ["true"]
    }
  }

  statement {
    sid     = "OwnJobsAndShadowTopics"
    actions = ["iot:Publish", "iot:Receive"]
    resources = [
      "${local.iot_arn}:topic/$aws/things/${local.thing_name}/jobs/*",
      "${local.iot_arn}:topic/$aws/things/${local.thing_name}/shadow/*",
    ]
  }

  statement {
    sid     = "OwnJobsAndShadowSubscriptions"
    actions = ["iot:Subscribe"]
    resources = [
      "${local.iot_arn}:topicfilter/$aws/things/${local.thing_name}/jobs/*",
      "${local.iot_arn}:topicfilter/$aws/things/${local.thing_name}/shadow/*",
    ]
  }
}

resource "aws_iot_policy" "device" {
  name   = "${var.name_prefix}-device"
  policy = data.aws_iam_policy_document.device.json
}

# --- Claim certificate and its policy --------------------------------------

locals {
  csr_topic       = "$aws/certificates/create-from-csr/json"
  provision_topic = "$aws/provisioning-templates/${local.template_name}/provision/json"
  claim_replies = flatten([
    for topic in [local.csr_topic, local.provision_topic] :
    ["${topic}/accepted", "${topic}/rejected"]
  ])
}

# Provisioning only: a new certificate from the device's CSR, then
# RegisterThing with this template. Nothing else.
data "aws_iam_policy_document" "claim" {
  statement {
    sid       = "ConnectForProvisioning"
    actions   = ["iot:Connect"]
    resources = ["${local.iot_arn}:client/${local.thing_prefix}*"]
  }

  statement {
    sid       = "RequestCertificateAndRegister"
    actions   = ["iot:Publish"]
    resources = ["${local.iot_arn}:topic/${local.csr_topic}", "${local.iot_arn}:topic/${local.provision_topic}"]
  }

  statement {
    sid       = "SubscribeToReplies"
    actions   = ["iot:Subscribe"]
    resources = [for t in local.claim_replies : "${local.iot_arn}:topicfilter/${t}"]
  }

  statement {
    sid       = "ReceiveReplies"
    actions   = ["iot:Receive"]
    resources = [for t in local.claim_replies : "${local.iot_arn}:topic/${t}"]
  }
}

resource "aws_iot_policy" "claim" {
  name   = "${var.name_prefix}-claim"
  policy = data.aws_iam_policy_document.claim.json
}

# AWS IoT signs the CSR made by make fleet-claim-init: the private key
# stays outside AWS and outside the state (GitHub secret FLEET_CLAIM_KEY).
# A new CSR (key rotation) replaces the certificate.
resource "aws_iot_certificate" "claim" {
  csr    = file("${local.fleet_dir}/claim.csr")
  active = true
}

resource "aws_iot_policy_attachment" "claim" {
  policy = aws_iot_policy.claim.name
  target = aws_iot_certificate.claim.arn
}

# --- Provisioning role -----------------------------------------------------

data "aws_iam_policy_document" "iot_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["iot.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

# What RegisterThing does with this template: create or update the thing,
# activate the device's certificate, attach it and the device policy, add
# the thing to its groups. A subset of AWSIoTThingsRegistration, limited
# to demoOTA's things, groups and device policy.
data "aws_iam_policy_document" "provisioning" {
  statement {
    sid = "RegisterDemoThings"
    actions = [
      "iot:CreateThing",
      "iot:DescribeThing",
      "iot:UpdateThing",
      "iot:ListThingPrincipals",
      "iot:ListThingGroupsForThing",
      "iot:AddThingToThingGroup",
      "iot:DescribeThingGroup",
      "iot:DescribeCertificate",
      "iot:UpdateCertificate",
      "iot:AttachThingPrincipal",
      "iot:ListPrincipalThings",
      "iot:AttachPolicy",
      # The template attaches the device policy with the older API
      # (AttachPrincipalPolicy, ListPolicyPrincipals), as AWS's managed
      # AWSIoTThingsRegistration allows (#72)
      "iot:AttachPrincipalPolicy",
      "iot:ListPrincipalPolicies",
      "iot:GetPolicy",
      "iot:ListTargetsForPolicy",
      "iot:ListPolicyPrincipals",
    ]
    resources = [
      "${local.iot_arn}:thing/${local.thing_prefix}*",
      "${local.iot_arn}:thinggroup/${var.name_prefix}-*",
      "${local.iot_arn}:cert/*",
      aws_iot_policy.device.arn,
    ]
  }

  # RegisterThing itself: AWS IoT runs the template as this role, and the
  # role must be allowed the call (no resource type in IAM). Without it
  # every RegisterThing is AccessDenied after the hook allowed it (#72).
  statement {
    sid       = "NoResourceType"
    actions   = ["iot:RegisterThing", "iot:ListAttachedPolicies"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "provisioning" {
  name                 = "${var.name_prefix}-provisioning"
  description          = "AWS IoT fleet provisioning (template ${local.template_name}): registers demoOTA devices"
  assume_role_policy   = data.aws_iam_policy_document.iot_trust.json
  permissions_boundary = local.boundary_arn
}

resource "aws_iam_role_policy" "provisioning" {
  name   = "${var.name_prefix}-provisioning-scope"
  role   = aws_iam_role.provisioning.id
  policy = data.aws_iam_policy_document.provisioning.json
}

# IAM is eventually consistent: AWS IoT refuses a provisioning role it
# cannot assume yet
resource "time_sleep" "provisioning_role" {
  create_duration = "15s"
  depends_on      = [aws_iam_role_policy.provisioning]
}

# --- Provisioning template -------------------------------------------------

resource "aws_iot_provisioning_template" "claim" {
  name                  = local.template_name
  description           = "demoOTA devices: provisioning by claim, serial numbers from fleet/devices.txt"
  provisioning_role_arn = aws_iam_role.provisioning.arn
  enabled               = true
  type                  = "FLEET_PROVISIONING"

  pre_provisioning_hook {
    target_arn      = aws_lambda_function.hook.arn
    payload_version = "2020-04-01"
  }

  # Role is always set by the hook from fleet/devices.txt (the device
  # cannot choose it); SerialNumber is normalised by the hook. A thing
  # that exists already (a re-flashed Pi) keeps its groups: a device
  # keeps the role it got when it first provisioned (#75).
  template_body = jsonencode({
    Parameters = {
      SerialNumber                = { Type = "String" }
      Role                        = { Type = "String", Default = "regular" }
      "AWS::IoT::Certificate::Id" = { Type = "String" }
    }
    Resources = {
      thing = {
        Type = "AWS::IoT::Thing"
        Properties = {
          ThingName        = { "Fn::Join" = ["", [local.thing_prefix, { Ref = "SerialNumber" }]] }
          AttributePayload = { serial = { Ref = "SerialNumber" } }
          ThingGroups = [
            aws_iot_thing_group.this["fleet"].name,
            { "Fn::Join" = ["", ["${var.name_prefix}-", { Ref = "Role" }]] },
          ]
        }
        OverrideSettings = {
          AttributePayload = "MERGE"
          ThingGroups      = "DO_NOTHING"
        }
      }
      certificate = {
        Type = "AWS::IoT::Certificate"
        Properties = {
          CertificateId = { Ref = "AWS::IoT::Certificate::Id" }
          Status        = "ACTIVE"
        }
      }
      policy = {
        Type       = "AWS::IoT::Policy"
        Properties = { PolicyName = aws_iot_policy.device.name }
      }
    }
  })

  depends_on = [
    time_sleep.provisioning_role,
    aws_lambda_permission.hook,
    # The template names the role groups by Role, not by reference
    aws_iot_thing_group.this,
  ]
}

# --- IoT Jobs: pre-signed URLs for released bundles ------------------------

data "aws_s3_bucket" "artifacts" {
  bucket = "${var.name_prefix}-artifacts-${local.account_id}"
}

# Signed release bundles only, as named by scripts/build-stamp.sh and
# uploaded by make bundle-upload: builds/<stamp>/<variant>/demo-ota-rpi4-<variant>-bundle_<stamp>.raucb
data "aws_iam_policy_document" "jobs_presign" {
  statement {
    sid       = "ReadReleasedBundles"
    actions   = ["s3:GetObject"]
    resources = ["${data.aws_s3_bucket.artifacts.arn}/builds/*/*/demo-ota-rpi4-*-bundle_*.raucb"]
  }
}

resource "aws_iam_role" "jobs_presign" {
  name                 = "${var.name_prefix}-jobs-presign"
  description          = "AWS IoT Jobs: pre-signed URLs for released RAUC bundles (read-only)"
  assume_role_policy   = data.aws_iam_policy_document.iot_trust.json
  permissions_boundary = local.boundary_arn
}

resource "aws_iam_role_policy" "jobs_presign" {
  name   = "${var.name_prefix}-jobs-presign-scope"
  role   = aws_iam_role.jobs_presign.id
  policy = data.aws_iam_policy_document.jobs_presign.json
}
