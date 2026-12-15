# ==========================================================================================
# 3. Leftover check: every hour a small Lambda function looks at what is RUNNING (not at the bill, which is
# a day late) and sends an e-mail if
#   - a cluster of the project runs longer than leftover_max_hours (a forgotten teardown), or
#   - there is no cluster, but billed resources of the project are left (an interrupted teardown).
# It finds ours by the Project + Owner tags (and EKS's own eks:cluster-name tag on the nodes), so it
# never reports anybody else's resources in a shared account. Read-only, except the SNS message.
# ==========================================================================================

data "aws_iam_policy_document" "leftover" {
  count = var.enable_leftover_check ? 1 : 0

  # Describe calls cannot be limited to resources: "*" (they only read)
  statement {
    sid = "ReadRunningResources"
    actions = [
      "ec2:DescribeInstances",
      "ec2:DescribeNatGateways",
      "ec2:DescribeAddresses",
      "ec2:DescribeVolumes",
      "elasticloadbalancing:DescribeLoadBalancers",
      "elasticloadbalancing:DescribeTags",
      "eks:ListClusters",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "ReadClusters"
    actions   = ["eks:DescribeCluster"]
    resources = ["arn:aws:eks:${var.region}:${data.aws_caller_identity.current.account_id}:cluster/*"]
  }

  statement {
    sid       = "SendAlert"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts[0].arn]
  }
}

module "leftover_check" {
  source = "./modules/scheduled-lambda"
  count  = var.enable_leftover_check ? 1 : 0

  name        = "${local.name}-leftovers"
  description = "Hourly: a forgotten cluster or leftovers of ${var.project_name} (cost guardian)"
  source_file = "${path.module}/lambda/leftover_check.py"
  handler     = "leftover_check.handler"
  policy_json = data.aws_iam_policy_document.leftover[0].json
  timeout     = 60

  schedule_expression = "rate(1 hour)"

  environment = {
    PROJECT       = var.project_name
    OWNER         = var.owner
    CLUSTER       = local.cluster
    MAX_HOURS     = tostring(var.leftover_max_hours)
    GRACE_MINUTES = "60" # without a cluster: report only what is older than this (apply-all creates NAT gateways before the cluster)
    TOPIC_ARN     = aws_sns_topic.alerts[0].arn
  }
}
