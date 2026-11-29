output "vpc_id" {
  description = "VPC ID"
  value       = module.network.vpc_id
}

output "cluster_name" {
  description = "EKS cluster name"
  value       = module.eks.cluster_name
}

output "kubeconfig_command" {
  description = "Command that configures kubectl for this cluster"
  value       = "aws eks update-kubeconfig --region ${var.aws_region} --name ${module.eks.cluster_name}"
}

output "instance_ids" {
  description = "EC2 instance IDs (aws ssm start-session --target <id>)"
  value       = module.ec2.instance_ids
}

output "argocd_url" {
  description = "Argo CD web UI"
  value       = "https://argocd.${var.domain_name}"
}

output "weather_url" {
  description = "Public application URL"
  value       = "https://weather.${var.domain_name}"
}

output "argocd_certificate_arn" {
  value = aws_acm_certificate_validation.argocd.certificate_arn
}

output "weather_certificate_arn" {
  value = aws_acm_certificate_validation.weather.certificate_arn
}

output "gitlab_url" {
  description = "GitLab web UI and Git over HTTPS (git clone https://git.<domain>/<group>/<project>.git)"
  value       = "https://git.${var.domain_name}"
}

output "weather_app_log_group" {
  description = "CloudWatch log group with all weather-app pod logs"
  value       = aws_cloudwatch_log_group.weather_app.name
}

output "log_forwarder_function" {
  value = aws_lambda_function.log_forwarder.function_name
}

output "log_forwarder_dlq_url" {
  value = aws_sqs_queue.log_forwarder_dlq.url
}
