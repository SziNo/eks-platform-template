output "node_role_name" {
  description = "IAM role of the Karpenter nodes (the EC2NodeClass refers to it by NAME)."
  value       = aws_iam_role.node.name
}

output "interruption_queue_name" {
  description = "SQS queue for interruption events (Helm value settings.interruptionQueue)."
  value       = aws_sqs_queue.interruption.name
}