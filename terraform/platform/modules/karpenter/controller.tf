# ==========================================================================================
# The Karpenter CONTROLLER (a pod in kube-system): its AWS rights, with Pod Identity (md 9.3).
# It launches and terminates EC2 instances and PASSES the node role to them (iam:PassRole, md 4.6).
# Scoping (md 4.5): Karpenter puts these tags on everything it creates, and the policies only allow
# actions on resources that carry them:
#   kubernetes.io/cluster/<cluster> = owned,  eks:eks-cluster-name = <cluster>,  karpenter.sh/nodepool = <name>
#
# SIX policies, split like the official CloudFormation template (checked against v1.15.4):
# one managed policy can be at most 6144 characters; a single policy with every statement would exceed it,
# and the apply would fail with LimitExceeded (a plan cannot show this). A role can have 10 managed policies.
# ==========================================================================================

data "aws_caller_identity" "current" {} # account ID for ARNs (safe: the same whoever runs it)

locals {
  account_id           = data.aws_caller_identity.current.account_id
  cluster_arn          = "arn:aws:eks:${var.region}:${local.account_id}:cluster/${var.cluster_name}"
  cluster_tag          = "kubernetes.io/cluster/${var.cluster_name}" # the "owned" tag key Karpenter sets
  ec2_arn              = "arn:aws:ec2:${var.region}:*"               # prefix for EC2 resource ARNs in our region
  instance_profile_arn = "arn:aws:iam::${local.account_id}:instance-profile/*"

  # Resources Karpenter creates when it launches a node
  ec2_created_resources = [
    "${local.ec2_arn}:fleet/*",
    "${local.ec2_arn}:instance/*",
    "${local.ec2_arn}:volume/*",
    "${local.ec2_arn}:network-interface/*",
    "${local.ec2_arn}:launch-template/*",
    "${local.ec2_arn}:spot-instances-request/*",
  ]

  service_account = "karpenter" # the chart's ServiceAccount (helm.tf); must match the association
}

# ==========================================================================================
# 1. Node lifecycle: launch, tag and terminate its OWN EC2 instances
# ==========================================================================================
data "aws_iam_policy_document" "node_lifecycle" {
  # Resources it only USES for a launch (AMI, subnet, SG ...): no tag condition possible, they are not Karpenter's
  statement {
    sid     = "AllowScopedEC2InstanceAccessActions"
    actions = ["ec2:RunInstances", "ec2:CreateFleet"]
    resources = [
      "arn:aws:ec2:${var.region}::image/*",
      "arn:aws:ec2:${var.region}::snapshot/*",
      "${local.ec2_arn}:security-group/*",
      "${local.ec2_arn}:subnet/*",
      "${local.ec2_arn}:capacity-reservation/*",
    ]
  }

  # Its OWN launch templates only (they carry the cluster tag)
  statement {
    sid       = "AllowScopedEC2LaunchTemplateAccessActions"
    actions   = ["ec2:RunInstances", "ec2:CreateFleet"]
    resources = ["${local.ec2_arn}:launch-template/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/${local.cluster_tag}"
      values   = ["owned"]
    }
    condition {
      test     = "StringLike"
      variable = "aws:ResourceTag/karpenter.sh/nodepool"
      values   = ["*"]
    }
  }

  # Creating instances etc. is only allowed if the REQUEST puts the cluster tags on them (aws:RequestTag)
  statement {
    sid       = "AllowScopedEC2InstanceActionsWithTags"
    actions   = ["ec2:RunInstances", "ec2:CreateFleet", "ec2:CreateLaunchTemplate"]
    resources = local.ec2_created_resources

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/${local.cluster_tag}"
      values   = ["owned"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/eks:eks-cluster-name"
      values   = [var.cluster_name]
    }
    condition {
      test     = "StringLike"
      variable = "aws:RequestTag/karpenter.sh/nodepool"
      values   = ["*"]
    }
  }

  # Tags only while creating (ec2:CreateAction), with the cluster tags
  statement {
    sid       = "AllowScopedResourceCreationTagging"
    actions   = ["ec2:CreateTags"]
    resources = local.ec2_created_resources

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/${local.cluster_tag}"
      values   = ["owned"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/eks:eks-cluster-name"
      values   = [var.cluster_name]
    }
    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["RunInstances", "CreateFleet", "CreateLaunchTemplate"]
    }
    condition {
      test     = "StringLike"
      variable = "aws:RequestTag/karpenter.sh/nodepool"
      values   = ["*"]
    }
  }

  # Later tagging of its OWN instances, and only these tag keys
  statement {
    sid       = "AllowScopedResourceTagging"
    actions   = ["ec2:CreateTags"]
    resources = ["${local.ec2_arn}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/${local.cluster_tag}"
      values   = ["owned"]
    }
    condition {
      test     = "StringLike"
      variable = "aws:ResourceTag/karpenter.sh/nodepool"
      values   = ["*"]
    }
    condition {
      test     = "StringEqualsIfExists" # checked only if the key is in the request
      variable = "aws:RequestTag/eks:eks-cluster-name"
      values   = [var.cluster_name]
    }
    condition {
      test     = "ForAllValues:StringEquals" # EVERY tag key in the request must be one of these
      variable = "aws:TagKeys"
      values   = ["eks:eks-cluster-name", "karpenter.sh/nodeclaim", "Name"]
    }
  }

  # Delete: only its OWN instances and launch templates (aws:ResourceTag)
  statement {
    sid     = "AllowScopedDeletion"
    actions = ["ec2:TerminateInstances", "ec2:DeleteLaunchTemplate"]
    resources = [
      "${local.ec2_arn}:instance/*",
      "${local.ec2_arn}:launch-template/*",
    ]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/${local.cluster_tag}"
      values   = ["owned"]
    }
    condition {
      test     = "StringLike"
      variable = "aws:ResourceTag/karpenter.sh/nodepool"
      values   = ["*"]
    }
  }
}

# ==========================================================================================
# 2. IAM integration: pass the node role, manage the instance profile made from it (md 4.6, 8.2)
# ==========================================================================================
data "aws_iam_policy_document" "iam_integration" {
  # iam:PassRole: ONLY the Karpenter node role, ONLY to EC2.
  # Without this limit, Karpenter could launch an instance with ANY role, e.g. an admin role.
  statement {
    sid       = "AllowPassingInstanceRole"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.node.arn]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]
    }
  }

  statement {
    sid       = "AllowScopedInstanceProfileCreationActions"
    actions   = ["iam:CreateInstanceProfile"]
    resources = [local.instance_profile_arn]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/${local.cluster_tag}"
      values   = ["owned"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/eks:eks-cluster-name"
      values   = [var.cluster_name]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/topology.kubernetes.io/region"
      values   = [var.region]
    }
    condition {
      test     = "StringLike"
      variable = "aws:RequestTag/karpenter.k8s.aws/ec2nodeclass"
      values   = ["*"]
    }
  }

  statement {
    sid       = "AllowScopedInstanceProfileTagActions"
    actions   = ["iam:TagInstanceProfile"]
    resources = [local.instance_profile_arn]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/${local.cluster_tag}"
      values   = ["owned"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/topology.kubernetes.io/region"
      values   = [var.region]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/${local.cluster_tag}"
      values   = ["owned"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/eks:eks-cluster-name"
      values   = [var.cluster_name]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/topology.kubernetes.io/region"
      values   = [var.region]
    }
    condition {
      test     = "StringLike"
      variable = "aws:ResourceTag/karpenter.k8s.aws/ec2nodeclass"
      values   = ["*"]
    }
    condition {
      test     = "StringLike"
      variable = "aws:RequestTag/karpenter.k8s.aws/ec2nodeclass"
      values   = ["*"]
    }
  }

  statement {
    sid = "AllowScopedInstanceProfileActions"
    actions = [
      "iam:AddRoleToInstanceProfile",
      "iam:RemoveRoleFromInstanceProfile",
      "iam:DeleteInstanceProfile",
    ]
    resources = [local.instance_profile_arn]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/${local.cluster_tag}"
      values   = ["owned"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/topology.kubernetes.io/region"
      values   = [var.region]
    }
    condition {
      test     = "StringLike"
      variable = "aws:ResourceTag/karpenter.k8s.aws/ec2nodeclass"
      values   = ["*"]
    }
  }
}

# ==========================================================================================
# 3. EKS integration: find the cluster's API endpoint
# ==========================================================================================
data "aws_iam_policy_document" "eks_integration" {
  statement {
    sid       = "AllowAPIServerEndpointDiscovery"
    actions   = ["eks:DescribeCluster"]
    resources = [local.cluster_arn]
  }
}

# ==========================================================================================
# 4. Interruption: read the SQS queue (interruption.tf)
# ==========================================================================================
data "aws_iam_policy_document" "interruption" {
  statement {
    sid       = "AllowInterruptionQueueActions"
    actions   = ["sqs:DeleteMessage", "sqs:GetQueueUrl", "sqs:ReceiveMessage"]
    resources = [aws_sqs_queue.interruption.arn]
  }
}

# ==========================================================================================
# 5. Zonal shift: if AWS shifts traffic away from an AZ (e.g. an AZ failure), do not launch nodes there
# ==========================================================================================
data "aws_iam_policy_document" "zonal_shift" {
  statement {
    sid       = "AllowZonalShiftStatusReadOnly"
    actions   = ["arc-zonal-shift:GetManagedResource"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "arc-zonal-shift:ResourceIdentifier"
      values   = [local.cluster_arn] # only for OUR cluster
    }
  }
}

# ==========================================================================================
# 6. Resource discovery: instance types, AMIs, prices, its instance profiles (read only)
# ==========================================================================================
data "aws_iam_policy_document" "resource_discovery" {
  statement {
    sid = "AllowRegionalReadActions"
    actions = [
      "ec2:DescribeAvailabilityZones",
      "ec2:DescribeImages",
      "ec2:DescribeInstances",
      "ec2:DescribeInstanceTypeOfferings",
      "ec2:DescribeInstanceTypes",
      "ec2:DescribeLaunchTemplates",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeSpotPriceHistory",
      "ec2:DescribeSubnets",
    ]
    resources = ["*"] # Describe actions cannot be limited to resources, so the REGION limits them

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.region]
    }
  }

  # The newest AMI IDs (e.g. Bottlerocket) are public SSM parameters
  statement {
    sid       = "AllowSSMReadActions"
    actions   = ["ssm:GetParameter"]
    resources = ["arn:aws:ssm:${var.region}::parameter/aws/service/*"]
  }

  # Instance prices, to pick the cheapest instance type that fits
  statement {
    sid       = "AllowPricingReadActions"
    actions   = ["pricing:GetProducts"]
    resources = ["*"]
  }

  # List actions cannot be limited to resources either
  statement {
    sid       = "AllowUnscopedInstanceProfileListAction"
    actions   = ["iam:ListInstanceProfiles"]
    resources = ["*"]
  }

  statement {
    sid       = "AllowInstanceProfileReadActions"
    actions   = ["iam:GetInstanceProfile"]
    resources = [local.instance_profile_arn]
  }
}

# ==========================================================================================
# The six customer managed policies (md 4.3), the controller role and its Pod Identity association
# ==========================================================================================
locals {
  # Policy name suffix => policy JSON (the same split as the official template)
  controller_policies = {
    node-lifecycle     = data.aws_iam_policy_document.node_lifecycle.json
    iam-integration    = data.aws_iam_policy_document.iam_integration.json
    eks-integration    = data.aws_iam_policy_document.eks_integration.json
    interruption       = data.aws_iam_policy_document.interruption.json
    zonal-shift        = data.aws_iam_policy_document.zonal_shift.json
    resource-discovery = data.aws_iam_policy_document.resource_discovery.json
  }
}

resource "aws_iam_policy" "controller" {
  for_each = local.controller_policies

  name        = "${var.cluster_name}-karpenter-${each.key}" # e.g. szino-project-eks-karpenter-node-lifecycle
  description = "Karpenter controller: ${each.key} (split like the official v1 CloudFormation template)"
  policy      = each.value
}

# The same generic Pod Identity trust as everywhere (md 9.3)
data "aws_iam_policy_document" "pod_identity_assume_role" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "controller" {
  name               = "${var.cluster_name}-karpenter-controller"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume_role.json
}

resource "aws_iam_role_policy_attachment" "controller" {
  for_each = aws_iam_policy.controller # same keys as the policies

  role       = aws_iam_role.controller.name
  policy_arn = each.value.arn
}

# Bridge 4: the karpenter ServiceAccount in kube-system gets the controller role
resource "aws_eks_pod_identity_association" "controller" {
  cluster_name    = var.cluster_name
  namespace       = "kube-system"
  service_account = local.service_account
  role_arn        = aws_iam_role.controller.arn
}