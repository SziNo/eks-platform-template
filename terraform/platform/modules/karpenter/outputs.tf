output "node_role_name" {
  description = "IAM role of the Karpenter nodes (the EC2NodeClass refers to it by NAME)."
  value       = module.node_role.role_name
}

output "interruption_queue_name" {
  description = "SQS queue for interruption events (Helm value settings.interruptionQueue)."
  value       = aws_sqs_queue.interruption.name
}