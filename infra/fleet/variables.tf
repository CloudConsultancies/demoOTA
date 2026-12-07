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

variable "hook_log_retention_days" {
  description = "Days the pre-provisioning hook's log (allowed and refused serial numbers) is kept"
  type        = number
  default     = 30
}
