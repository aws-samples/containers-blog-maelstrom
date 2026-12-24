output "cluster_name" {
  value = module.eks.cluster_name
}

output "cluster_endpoint" {
  value = module.eks.cluster_endpoint
}

output "cluster_certificate_authority_data" {
  value = module.eks.cluster_certificate_authority_data
}

output "region" {
  value = var.region
}

output "eks_version" {
  value = var.eks_version
}

output "amp_workspace_id" {
  value = aws_prometheus_workspace.eval.id
}

# Prometheus-compatible base URL (append api/v1/remote_write or api/v1/query).
output "amp_endpoint" {
  value = aws_prometheus_workspace.eval.prometheus_endpoint
}
