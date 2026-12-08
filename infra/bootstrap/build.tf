# ---------------------------------------------------------------------------
# Build roles: GitHub Actions starts an ephemeral on-demand EC2 builder
# (#19; on-demand since #30, because the AWS Organization's SCP denies spot).
#
#   demo-ota-build         main only           main builds (cache read/write)
#   demo-ota-build-branch  issue/* branches    branch builds (cache read only)
#
# Each role may only:
# - launch on-demand instances of the allowed types from its own launch
#   template (tagged BuildKind=<kind> by infra/build), with its own host
#   instance profile, in the default VPC, from a Canonical AMI;
# - terminate (and read the console of) its own kind's instances;
# - read the build's outputs and log under its prefix in the artifacts
#   bucket;
# - main only: upload the bundles signed with the release key, one per
#   image variant, and the updated build-info files to
#   builds/<stamp>/<variant>/ (#21, names #41, variants #23, #52). The
#   throwaway-signed bundles (unsigned/...-bundle-UNSIGNED_*) don't match
#   the pattern: they can't be published. The signing job itself
#   runs in the "release" environment, whose subject no role trusts;
# - both kinds: upload green's SD card image with the fleet's Wi-Fi and its
#   block map, update its build-info file, and delete the builder's card
#   without Wi-Fi (no-wifi/...-sdcard-NO-WIFI_*) under its own prefix (#45,
#   scripts/sdcard-data.sh). The card without Wi-Fi doesn't match the
#   upload pattern: it can't be published under the final name.
# The role itself never touches the cache: only the host does, through
# its instance profile (infra/build), so the read-only cache of branch
# builds is enforced on the host's credentials.
# Workflows from forks get a pull request subject (ref:refs/pull/N/merge),
# which neither role trusts.
# ---------------------------------------------------------------------------
locals {
  # The image variants (yocto/kas/variants/, #23, #52, #54); only green has
  # an SD card image
  image_variants = ["green", "blue", "red-app-init", "red-app-run", "red-boot"]

  build_kinds = {
    main = {
      role_name = "${var.name_prefix}-build"
      sub_test  = "StringEquals"
      sub       = "${local.sub_prefix}:ref:refs/heads/main"
      prefix    = "builds"
      host_role = "${var.name_prefix}-build-host"
      # The signed bundles (scripts/bundle.sh upload), green's SD card
      # image with Wi-Fi (scripts/sdcard-data.sh upload) and the build-info
      # files (names: scripts/build-stamp.sh)
      publish = concat(
        [for v in local.image_variants : "builds/*/${v}/demo-ota-rpi4-${v}-bundle_*.raucb"],
        [for v in local.image_variants : "builds/*/${v}/demo-ota-rpi4-${v}-build-info_*.json"],
        [
          "builds/*/green/demo-ota-rpi4-green-sdcard_*.wic.xz",
          "builds/*/green/demo-ota-rpi4-green-sdcard_*.wic.bmap",
        ],
      )
    }
    branch = {
      role_name = "${var.name_prefix}-build-branch"
      sub_test  = "StringLike"
      sub       = "${local.sub_prefix}:ref:refs/heads/issue/*"
      prefix    = "branches"
      host_role = "${var.name_prefix}-build-host-branch"
      # Green's SD card image with Wi-Fi and its build-info file; no
      # bundle is signed for branch builds
      publish = [
        "branches/*/green/demo-ota-rpi4-green-sdcard_*.wic.xz",
        "branches/*/green/demo-ota-rpi4-green-sdcard_*.wic.bmap",
        "branches/*/green/demo-ota-rpi4-green-build-info_*.json",
      ]
    }
  }

  build_role_arns = [
    for k in local.build_kinds : "arn:aws:iam::${local.account_id}:role/${k.role_name}"
  ]

  # Owned by infra/storage; the name follows its convention
  artifacts_bucket_arn = "arn:aws:s3:::${var.name_prefix}-artifacts-${local.account_id}"

  ec2_arn = "arn:aws:ec2:${var.region}:${local.account_id}"
}

data "aws_iam_policy_document" "trust_build" {
  for_each = local.build_kinds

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
    condition {
      test     = each.value.sub_test
      variable = "${local.github_oidc_host}:sub"
      values   = [each.value.sub]
    }
  }
}

data "aws_iam_policy_document" "build" {
  for_each = local.build_kinds

  # The launch template of this kind only (infra/build tags it). Its ID
  # is not known here, so the tag identifies it.
  statement {
    sid       = "RunFromOwnLaunchTemplate"
    actions   = ["ec2:RunInstances"]
    resources = ["${local.ec2_arn}:launch-template/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/BuildKind"
      values   = [each.key]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = [var.project_tag]
    }
  }

  # The instance: on-demand, an allowed type, this kind's instance profile, and
  # the tags in the request (make build-remote passes them explicitly)
  statement {
    sid       = "RunOnDemandBuilder"
    actions   = ["ec2:RunInstances"]
    resources = ["${local.ec2_arn}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:InstanceType"
      values   = var.build_instance_types
    }
    condition {
      test     = "StringEquals"
      variable = "ec2:InstanceMarketType"
      values   = ["on-demand"]
    }
    condition {
      test     = "ArnEquals"
      variable = "ec2:InstanceProfile"
      values   = ["arn:aws:iam::${local.account_id}:instance-profile/${each.value.host_role}"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/Project"
      values   = [var.project_tag]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/BuildKind"
      values   = [each.key]
    }
  }

  # What RunInstances creates or uses alongside the instance. A subnet of
  # another VPC fails, because the security group is in the default VPC.
  statement {
    sid     = "RunInstancesResources"
    actions = ["ec2:RunInstances"]
    resources = [
      "${local.ec2_arn}:volume/*",
      "${local.ec2_arn}:network-interface/*",
      "${local.ec2_arn}:subnet/*",
    ]
  }

  statement {
    sid       = "RunWithOwnSecurityGroup"
    actions   = ["ec2:RunInstances"]
    resources = ["${local.ec2_arn}:security-group/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = [var.project_tag]
    }
  }

  # Public images have no account in their ARN. EC2 reports Canonical, a
  # verified provider, as ec2:Owner "amazon" (#33); the image's own
  # account (aws:ResourceAccount) narrows that to Canonical's images, so
  # a request can't swap in another Amazon or verified-provider AMI.
  statement {
    sid       = "RunFromCanonicalImage"
    actions   = ["ec2:RunInstances"]
    resources = ["arn:aws:ec2:${var.region}::image/*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:Owner"
      values   = ["amazon"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceAccount"
      values   = [var.ubuntu_ami_owner]
    }
  }

  statement {
    sid     = "TagOnLaunch"
    actions = ["ec2:CreateTags"]
    resources = [
      "${local.ec2_arn}:instance/*",
      "${local.ec2_arn}:volume/*",
      "${local.ec2_arn}:network-interface/*",
    ]
    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["RunInstances"]
    }
  }

  statement {
    sid       = "PassOwnHostRole"
    actions   = ["iam:PassRole"]
    resources = ["arn:aws:iam::${local.account_id}:role/${each.value.host_role}"]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]
    }
  }

  # Teardown (make build-host-down) and launcher errors (console output)
  statement {
    sid       = "ManageOwnBuilders"
    actions   = ["ec2:TerminateInstances", "ec2:GetConsoleOutput"]
    resources = ["${local.ec2_arn}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/BuildKind"
      values   = [each.key]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = [var.project_tag]
    }
  }

  # Describe actions have no resource-level permissions
  statement {
    sid       = "Describe"
    actions   = ["ec2:Describe*"]
    resources = ["*"]
  }

  # The build's outputs and log (written by the host)
  statement {
    sid       = "ListOwnOutputs"
    actions   = ["s3:ListBucket"]
    resources = [local.artifacts_bucket_arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${each.value.prefix}/*"]
    }
  }

  statement {
    sid       = "ReadOwnOutputs"
    actions   = ["s3:GetObject"]
    resources = ["${local.artifacts_bucket_arn}/${each.value.prefix}/*"]
  }

  # The published outputs (local.build_kinds: publish), nothing else. The
  # bucket is versioned, so the builder's build-info file stays as an
  # older version.
  statement {
    sid       = "PublishOutputs"
    actions   = ["s3:PutObject", "s3:AbortMultipartUpload"]
    resources = [for p in each.value.publish : "${local.artifacts_bucket_arn}/${p}"]
  }

  # The builder's card without Wi-Fi, once the card with Wi-Fi is up. A
  # delete marker only (versioned bucket): the old version expires with
  # the other noncurrent versions (infra/storage).
  statement {
    sid       = "DeleteCardWithoutWifi"
    actions   = ["s3:DeleteObject"]
    resources = ["${local.artifacts_bucket_arn}/${each.value.prefix}/*/green/no-wifi/demo-ota-rpi4-green-sdcard-NO-WIFI_*"]
  }
}

resource "aws_iam_role" "build" {
  for_each = local.build_kinds

  name               = each.value.role_name
  description        = "GitHub Actions, ${each.key == "main" ? "main" : "issue/* branches"} of ${var.github_owner}/${var.github_repository}: starts ${each.key} Yocto builders"
  assume_role_policy = data.aws_iam_policy_document.trust_build[each.key].json
  # A build may run up to the builder's 5 h limit; GitHub stops a job after 6 h
  max_session_duration = 21600

  depends_on = [aws_iam_openid_connect_provider.github]
}

resource "aws_iam_role_policy" "build" {
  for_each = local.build_kinds

  name   = "${each.value.role_name}-scope"
  role   = aws_iam_role.build[each.key].id
  policy = data.aws_iam_policy_document.build[each.key].json
}
