# ---------------------------------------------------------------------------
# Release role (#98): the Release workflow (docs/releasing.md) copies the
# outputs of a main build to release/R<x.y.z>/ in the artifacts bucket.
#
#   demo-ota-release   main only   no EC2, no cache, no delete
#
# It may only:
# - list builds/ and release/, and read the objects there (the build to
#   release, objects of a release that a re-run finds already uploaded);
# - read the bucket's lifecycle rules: the retention of a release is the
#   rule expire-releases of infra/storage (release_retention_days);
# - upload new objects under release/: every PutObject must carry
#   If-None-Match (S3 refuses it if the key exists) and an Object Lock in
#   governance mode, so nothing under release/ is ever overwritten and
#   everything is locked. It can't lift a lock (no
#   s3:BypassGovernanceRetention) and can't delete.
# A build the release needs runs in the Build workflow under the build
# roles (build.tf), not under this one. Tags and the GitHub release are
# made with the job's GITHUB_TOKEN, not with AWS.
# ---------------------------------------------------------------------------
locals {
  release_role_name = "${var.name_prefix}-release"
}

data "aws_iam_policy_document" "trust_release" {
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
    # A job with an environment gets an ":environment:<name>" subject:
    # the release job has none
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_host}:sub"
      values   = ["${local.sub_prefix}:ref:refs/heads/main"]
    }
  }
}

data "aws_iam_policy_document" "release" {
  statement {
    sid       = "ListBuildsAndReleases"
    actions   = ["s3:ListBucket"]
    resources = [local.artifacts_bucket_arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["builds/*", "release/*"]
    }
  }

  statement {
    sid     = "ReadBuildsAndReleases"
    actions = ["s3:GetObject"]
    resources = [
      "${local.artifacts_bucket_arn}/builds/*",
      "${local.artifacts_bucket_arn}/release/*",
    ]
  }

  # The retention days (lifecycle rule expire-releases, infra/storage)
  statement {
    sid       = "ReadRetention"
    actions   = ["s3:GetLifecycleConfiguration"]
    resources = [local.artifacts_bucket_arn]
  }

  # New objects only, each locked in governance mode.
  statement {
    sid       = "UploadNewLockedReleaseObjects"
    actions   = ["s3:PutObject"]
    resources = ["${local.artifacts_bucket_arn}/release/*"]
    condition {
      test     = "Null"
      variable = "s3:if-none-match"
      values   = ["false"]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:object-lock-mode"
      values   = ["GOVERNANCE"]
    }
  }

  # The lock headers of that PutObject. S3 authorizes PutObjectRetention
  # as a separate action, whose request context has no s3:if-none-match,
  # so it cannot share the statement above. Governance mode without
  # s3:BypassGovernanceRetention: a lock can be set or extended, never
  # shortened or removed.
  statement {
    sid       = "LockReleaseObjects"
    actions   = ["s3:PutObjectRetention"]
    resources = ["${local.artifacts_bucket_arn}/release/*"]
    condition {
      test     = "StringEquals"
      variable = "s3:object-lock-mode"
      values   = ["GOVERNANCE"]
    }
  }
}

resource "aws_iam_role" "release" {
  name               = local.release_role_name
  description        = "GitHub Actions, main of ${var.github_owner}/${var.github_repository}: copies a build to release/ in the artifacts bucket, locked"
  assume_role_policy = data.aws_iam_policy_document.trust_release.json

  depends_on = [aws_iam_openid_connect_provider.github]
}

resource "aws_iam_role_policy" "release" {
  name   = "${local.release_role_name}-scope"
  role   = aws_iam_role.release.id
  policy = data.aws_iam_policy_document.release.json
}
