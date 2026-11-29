output "launch_templates" {
  description = "Launch template name by build kind (make build-remote uses them by name)"
  value       = { for k, t in aws_launch_template.builder : k => t.name }
}

output "ami" {
  description = "Ubuntu AMI the launch templates boot from"
  value       = "${data.aws_ami.ubuntu.id} (${data.aws_ami.ubuntu.name})"
}
