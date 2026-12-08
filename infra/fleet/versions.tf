terraform {
  required_version = ">= 1.10" # S3 native locking (use_lockfile)

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.13"
    }
  }

  # State in the bootstrap's bucket, under fleet/. The bucket name is
  # passed at init time (make infra-init, AWS_TFSTATE_BUCKET in CI).
  backend "s3" {
    key          = "fleet/terraform.tfstate"
    region       = "eu-north-1"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = var.region

  # Project=demoOTA: cost allocation, the budget filter and the apply
  # role's tag conditions rely on it.
  default_tags {
    tags = {
      Project   = var.project_tag
      ManagedBy = "terraform"
      Stack     = "demo-ota-fleet"
    }
  }
}
