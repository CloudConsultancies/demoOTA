output "thing_groups" {
  description = "Thing group names by role"
  value       = { for k, g in aws_iot_thing_group.this : k => g.name }
}

output "provisioning_template" {
  description = "Fleet provisioning template the devices register with"
  value       = aws_iot_provisioning_template.claim.name
}

output "devices" {
  description = "Allowed serial numbers and their roles (fleet/devices.txt)"
  value       = { for serial, roles in local.devices : serial => roles[0] }
}

# Stored as GitHub repository variables by make fleet-github-vars. None is
# secret: the claim certificate is public, its key is the secret
# FLEET_CLAIM_KEY (make fleet-claim-github-secret).
output "github_variables" {
  description = "GitHub Actions repository variables"
  value = {
    FLEET_IOT_ENDPOINT          = data.aws_iot_endpoint.data.endpoint_address
    FLEET_PROVISIONING_TEMPLATE = aws_iot_provisioning_template.claim.name
    # The provider marks every certificate PEM sensitive; a certificate is
    # public, its key is not in this state
    FLEET_CLAIM_CERT            = nonsensitive(aws_iot_certificate.claim.certificate_pem)
    FLEET_JOBS_PRESIGN_ROLE_ARN = aws_iam_role.jobs_presign.arn
  }
}
