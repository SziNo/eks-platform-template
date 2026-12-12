# ==========================================================================================
# Interruption handling: AWS tells Karpenter in advance when it will take a node away
# (spot interruption, rebalance, scheduled maintenance, instance state changes).
# Karpenter then drains the node in time instead of the pods dying suddenly.
#   AWS events -> EventBridge rules -> SQS queue -> Karpenter controller (reads it with its own role, controller.tf)
# ==========================================================================================

resource "aws_sqs_queue" "interruption" {
  name                      = "${var.cluster_name}-karpenter"
  message_retention_seconds = 300  # an interruption message is useless after a few minutes
  sqs_managed_sse_enabled   = true # encryption at rest with SQS-managed keys (free)
}

# Queue policy = a RESOURCE-BASED policy (md 4.3): it lives on the queue and says WHO can send to it.
# That is why it has `principals` (here: AWS services, md 4.1), like the S3 bucket policy in phase 0.
data "aws_iam_policy_document" "interruption_queue" {
  # EventBridge delivers the events into the queue
  statement {
    sid       = "AllowEventBridgeToSend"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.interruption.arn]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com", "sqs.amazonaws.com"]
    }
  }

  # Same idea as the state bucket (phase 0): no unencrypted access. An explicit Deny always wins (md 4.4).
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["sqs:*"]
    resources = [aws_sqs_queue.interruption.arn]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_sqs_queue_policy" "interruption" {
  queue_url = aws_sqs_queue.interruption.url
  policy    = data.aws_iam_policy_document.interruption_queue.json
}

locals {
  # The events Karpenter listens to: name => EventBridge event pattern (source + detail-type)
  interruption_events = {
    spot-interruption = {
      source      = ["aws.ec2"]
      detail-type = ["EC2 Spot Instance Interruption Warning"] # about 2 minutes warning
    }
    rebalance = {
      source      = ["aws.ec2"]
      detail-type = ["EC2 Instance Rebalance Recommendation"] # the spot instance is at higher risk
    }
    instance-state-change = {
      source      = ["aws.ec2"]
      detail-type = ["EC2 Instance State-change Notification"] # stopping / terminated (even by hand)
    }
    scheduled-change = {
      source      = ["aws.health"]
      detail-type = ["AWS Health Event"] # planned AWS maintenance on the host, days in advance
    }
  }
}

resource "aws_cloudwatch_event_rule" "interruption" {
  for_each = local.interruption_events

  name          = "${var.cluster_name}-karpenter-${each.key}"
  event_pattern = jsonencode(each.value) # the map above, as the JSON EventBridge expects
}

# Where a matching event goes: into the SQS queue
resource "aws_cloudwatch_event_target" "interruption" {
  for_each = aws_cloudwatch_event_rule.interruption # same keys as the rules

  rule = each.value.name
  arn  = aws_sqs_queue.interruption.arn
}