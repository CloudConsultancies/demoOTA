# ---------------------------------------------------------------------------
# Fleet role (#75): the Rollout workflow (docs/rollout.md) rolls a signed
# bundle out to a thing group as an AWS IoT job.
#
#   demo-ota-fleet   main only   jobs demo-ota-rollout-* only
#
# It may only:
# - read the build-info files of builds (the bundle's version, file and
#   SHA-256 for the job document). Not the bundles: devices download them
#   through URLs that IoT Jobs pre-signs with demo-ota-jobs-presign;
# - create rollout jobs for demoOTA's thing groups, tagged, and read and
#   cancel them (the workflow cancels a job that doesn't finish in time);
# - read the executions of rollout jobs on demoOTA's things (the
#   per-device result);
# - pass demo-ota-jobs-presign to AWS IoT (presignedUrlConfig of a job).
# Nothing else: no S3 writes, no thing or group changes, no job deletion.
# ---------------------------------------------------------------------------
locals {
  fleet_role_name = "${var.name_prefix}-fleet"
  iot_arn         = "arn:aws:iot:${var.region}:${local.account_id}"
  rollout_jobs    = "${local.iot_arn}:job/${var.name_prefix}-rollout-*"
}

data "aws_iam_policy_document" "trust_fleet" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
    # The rollout jobs have no environment
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_host}:sub"
      values   = ["${local.sub_prefix}:ref:refs/heads/main"]
    }
  }
}

data "aws_iam_policy_document" "fleet" {
  # builds/<stamp>/<variant>/demo-ota-rpi4-<variant>-build-info_<stamp>.json
  statement {
    sid       = "ReadBuildInfo"
    actions   = ["s3:GetObject"]
    resources = ["${local.artifacts_bucket_arn}/builds/*/*/demo-ota-rpi4-*-build-info_*.json"]
  }

  # CreateJob is authorized on the job and on each target group
  statement {
    sid     = "CreateRolloutJobs"
    actions = ["iot:CreateJob"]
    resources = [
      local.rollout_jobs,
      "${local.iot_arn}:thinggroup/${var.name_prefix}-*",
    ]
  }

  # Tags given to CreateJob (Project, BuildStamp, Variant)
  statement {
    sid       = "TagRolloutJobs"
    actions   = ["iot:TagResource"]
    resources = [local.rollout_jobs]
  }

  statement {
    sid = "ReadAndCancelRolloutJobs"
    actions = [
      "iot:DescribeJob",
      "iot:ListJobExecutionsForJob",
      "iot:CancelJob",
    ]
    resources = [local.rollout_jobs]
  }

  # IAM authorizes DescribeJobExecution on the job and on the thing: with
  # the thing alone it is AccessDenied on the job (first rollout run, #75)
  statement {
    sid     = "ReadJobExecutions"
    actions = ["iot:DescribeJobExecution"]
    resources = [
      local.rollout_jobs,
      "${local.iot_arn}:thing/${var.name_prefix}-*",
    ]
  }

  statement {
    sid       = "PassPresignRoleToIot"
    actions   = ["iam:PassRole"]
    resources = ["arn:aws:iam::${local.account_id}:role/${var.name_prefix}-jobs-presign"]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["iot.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "fleet" {
  name               = local.fleet_role_name
  description        = "GitHub Actions, main of ${var.github_owner}/${var.github_repository}: rolls signed bundles out to the fleet as IoT jobs"
  assume_role_policy = data.aws_iam_policy_document.trust_fleet.json

  depends_on = [aws_iam_openid_connect_provider.github]
}

resource "aws_iam_role_policy" "fleet" {
  name   = "${local.fleet_role_name}-scope"
  role   = aws_iam_role.fleet.id
  policy = data.aws_iam_policy_document.fleet.json
}
