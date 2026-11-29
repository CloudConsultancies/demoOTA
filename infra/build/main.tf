# ---------------------------------------------------------------------------
# Ephemeral spot EC2 builder for the Yocto image. Two kinds, the same
# apart from the instance profile and the BuildKind tag:
#
#   main    demo-ota-build         host demo-ota-build-host         cache read/write, outputs builds/
#   branch  demo-ota-build-branch  host demo-ota-build-host-branch  cache read only,  outputs branches/
#
# GitHub Actions starts a builder with the bootstrap role of the same kind
# (infra/bootstrap/build.tf), which may use only that kind's launch
# template and instance profile. The builder terminates when it shuts
# down, at the latest after max_build_hours. No inbound access: no SSH,
# no SSM. See README.md.
# ---------------------------------------------------------------------------
data "aws_caller_identity" "current" {}

data "aws_vpc" "default" {
  default = true
}

# Canonical's current Ubuntu 24.04 AMI. The ID is pinned in the launch
# template version; a new Canonical release shows up in the next plan.
data "aws_ssm_parameter" "ubuntu" {
  name = var.ubuntu_ami_parameter
}

# Checks that the parameter points at a Canonical image, and gives the
# root device name for the volume mapping
data "aws_ami" "ubuntu" {
  owners = ["099720109477"] # Canonical
  filter {
    name   = "image-id"
    values = [data.aws_ssm_parameter.ubuntu.insecure_value]
  }
}

locals {
  account_id = data.aws_caller_identity.current.account_id

  # Owned by infra/storage; the names follow its convention
  cache_bucket     = "${var.name_prefix}-cache-${local.account_id}"
  artifacts_bucket = "${var.name_prefix}-artifacts-${local.account_id}"
  records_bucket   = "${var.name_prefix}-records-${local.account_id}"
  boundary_arn     = "arn:aws:iam::${local.account_id}:policy/${var.name_prefix}-boundary"

  kinds = {
    main = {
      template    = "${var.name_prefix}-build"
      host        = "${var.name_prefix}-build-host"
      prefix      = "builds"
      cache_write = true
    }
    branch = {
      template = "${var.name_prefix}-build-branch"
      host     = "${var.name_prefix}-build-host-branch"
      prefix   = "branches"
      # Unreviewed code must not write sstate that later main builds (and
      # signed images) reuse
      cache_write = false
    }
  }
}

# --- Network ---------------------------------------------------------------

# Default VPC, public IPv4 while the builder runs (no NAT gateway). S3 in
# the same region is reached over the internet gateway at no transfer
# cost, so there is no VPC endpoint (it would change the shared default
# VPC's route table).
resource "aws_security_group" "builder" {
  name        = "${var.name_prefix}-build"
  description = "demoOTA Yocto builders: no inbound, all outbound"
  vpc_id      = data.aws_vpc.default.id

  # No ingress rules: no SSH, no SSM
  egress {
    description = "Package mirrors, GitHub, Yocto upstreams, S3"
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.name_prefix}-build"
  }
}

# --- Host roles (instance profiles) ----------------------------------------

data "aws_iam_policy_document" "host_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "host" {
  for_each = local.kinds

  statement {
    sid       = "ListCache"
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.cache_bucket}"]
  }

  statement {
    sid       = "ReadCache"
    actions   = ["s3:GetObject"]
    resources = ["arn:aws:s3:::${local.cache_bucket}/*"]
  }

  dynamic "statement" {
    for_each = each.value.cache_write ? [1] : []
    content {
      sid       = "WriteCache"
      actions   = ["s3:PutObject", "s3:AbortMultipartUpload"]
      resources = ["arn:aws:s3:::${local.cache_bucket}/*"]
    }
  }

  # Explicit, so a later grant cannot open it by accident
  dynamic "statement" {
    for_each = each.value.cache_write ? [] : [1]
    content {
      sid       = "DenyCacheWrites"
      effect    = "Deny"
      actions   = ["s3:PutObject*", "s3:DeleteObject*", "s3:RestoreObject"]
      resources = ["arn:aws:s3:::${local.cache_bucket}/*"]
    }
  }

  # Outputs and the build log, under this kind's prefix only
  statement {
    sid       = "ListOwnOutputs"
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.artifacts_bucket}"]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${each.value.prefix}/*"]
    }
  }

  statement {
    sid       = "WriteOwnOutputs"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload"]
    resources = ["arn:aws:s3:::${local.artifacts_bucket}/${each.value.prefix}/*"]
  }

  # No records, no signing material, ever
  statement {
    sid       = "DenyRecords"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = ["arn:aws:s3:::${local.records_bucket}", "arn:aws:s3:::${local.records_bucket}/*"]
  }

  statement {
    sid       = "DenySigningMaterial"
    effect    = "Deny"
    actions   = ["kms:*", "secretsmanager:*", "ssm:GetParameter*", "acm-pca:*"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "host" {
  for_each = local.kinds

  name                 = each.value.host
  description          = "demoOTA Yocto builder (${each.key} builds): cache ${each.value.cache_write ? "read/write" : "read only"}, outputs under ${each.value.prefix}/"
  assume_role_policy   = data.aws_iam_policy_document.host_trust.json
  permissions_boundary = local.boundary_arn
}

resource "aws_iam_role_policy" "host" {
  for_each = local.kinds

  name   = "${each.value.host}-scope"
  role   = aws_iam_role.host[each.key].id
  policy = data.aws_iam_policy_document.host[each.key].json
}

resource "aws_iam_instance_profile" "host" {
  for_each = local.kinds

  name = each.value.host
  role = aws_iam_role.host[each.key].name
}

# --- Launch templates ------------------------------------------------------

resource "aws_launch_template" "builder" {
  for_each = local.kinds

  name                   = each.value.template
  description            = "demoOTA Yocto builder, ${each.key} builds"
  update_default_version = true

  image_id      = data.aws_ami.ubuntu.id
  instance_type = var.instance_type

  # A shutdown from inside (end of build, time limit) terminates it
  instance_initiated_shutdown_behavior = "terminate"

  instance_market_options {
    market_type = "spot"
    spot_options {
      spot_instance_type             = "one-time"
      instance_interruption_behavior = "terminate"
    }
  }

  iam_instance_profile {
    arn = aws_iam_instance_profile.host[each.key].arn
  }

  network_interfaces {
    device_index                = 0
    associate_public_ip_address = true
    security_groups             = [aws_security_group.builder.id]
    delete_on_termination       = true
  }

  block_device_mappings {
    device_name = data.aws_ami.ubuntu.root_device_name
    ebs {
      volume_type           = "gp3"
      volume_size           = var.root_volume_gb
      delete_on_termination = true
      encrypted             = true # AWS-managed key, no charge
    }
  }

  # IMDSv2 only; the launcher reads its build parameters from the
  # instance tags (BuildCommit, BuildKind)
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "enabled"
  }

  user_data = base64encode(templatefile("${path.module}/user-data.sh.tftpl", {
    build_kind        = each.key
    max_build_minutes = var.max_build_hours * 60
    repository        = var.github_repository
    cache_bucket      = local.cache_bucket
    artifacts_bucket  = local.artifacts_bucket
    outputs_prefix    = each.value.prefix
  }))

  # The RunInstances call passes the instance tags as well (the build
  # roles require them in the request); these tag what else it creates
  dynamic "tag_specifications" {
    for_each = ["instance", "volume", "network-interface", "spot-instances-request"]
    content {
      resource_type = tag_specifications.value
      tags = {
        Project   = var.project_tag
        BuildKind = each.key
        Name      = each.value.template
      }
    }
  }

  # Identifies the template to the build role of this kind
  tags = {
    BuildKind = each.key
  }
}
