variable "region" {
  description = "AWS region of the demo (the bootstrap roles allow only this one)"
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

variable "github_repository" {
  description = "owner/name of this repository; the builder fetches its build script from it (public, HTTPS)"
  type        = string
  default     = "CloudConsultancies/demoOTA"
}

variable "instance_type" {
  description = <<-EOT
    Default instance type of the launch templates. make build-remote may
    pick another one when on-demand capacity is short; the bootstrap's
    build_instance_types lists what the build roles may launch, and this
    one must be in that list.
  EOT
  type        = string
  default     = "c6i.4xlarge"
}

variable "root_volume_gb" {
  description = "Size of the builder's gp3 root volume (Yocto work dir, downloads, sstate)"
  type        = number
  default     = 150
}

variable "max_build_hours" {
  description = <<-EOT
    Hard time limit: the builder powers off (and so terminates) this many
    hours after boot, even if the build hangs. Below GitHub's 6 h job
    limit, so the workflow sees the end.
  EOT
  type        = number
  default     = 5

  validation {
    condition     = var.max_build_hours >= 1 && var.max_build_hours <= 5
    error_message = "max_build_hours must be between 1 and 5 (GitHub stops a job after 6 h)."
  }
}

variable "ubuntu_ami_parameter" {
  description = "Canonical's public SSM parameter with the current Ubuntu 24.04 LTS (x86_64, gp3) AMI ID"
  type        = string
  default     = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}
