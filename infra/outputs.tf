output "cluster_name" {
  description = "Name of the EKS cluster (for: aws eks update-kubeconfig --name <this>)."
  value       = module.eks.cluster_name
}

output "vpc_id" {
  description = "ID of the VPC."
  value       = module.network.vpc_id
}