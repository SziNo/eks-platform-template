# ==========================================================================================
# Karpenter itself (the controller), from its official OCI Helm chart.
# The chart also installs the CRDs (NodePool, EC2NodeClass, NodeClaim); our own NodePool / EC2NodeClass
# come from a small local chart below, AFTER this release (the CRDs must exist first).
# ==========================================================================================
resource "helm_release" "karpenter" {
  name       = "karpenter"
  repository = "oci://public.ecr.aws/karpenter" # OCI registry: a chart stored like a container image
  chart      = "karpenter"
  version    = var.chart_version
  namespace  = "kube-system"

  values = [yamlencode({
    settings = {
      clusterName       = var.cluster_name
      interruptionQueue = aws_sqs_queue.interruption.name # interruption.tf
    }

    serviceAccount = {
      name = local.service_account # "karpenter": must match the Pod Identity association (controller.tf)
      # No eks.amazonaws.com/role-arn annotation: that would be IRSA (md 9.2)
    }

    controller = {
      # IMDS is out of reach for pods (hop limit 1, md 8.4): the region is given explicitly, like for the LB Controller
      env = [
        { name = "AWS_REGION", value = var.region },
      ]
    }

    # Karpenter must NOT run on nodes it launches itself (chicken-and-egg, md 13.4):
    # the system managed node group (label from phase 2)
    nodeSelector = {
      "node-role" = "system"
    }
  })]

  # The controller role, its policies and its association must exist before the pods start (md 9.7).
  # depends_on on a whole module: waits for every resource in it.
  depends_on = [module.controller_role]
}

# ==========================================================================================
# Our own EC2NodeClass + NodePool, from the local chart in charts/karpenter-nodes.
# Why a local chart (not kubernetes_manifest): kubernetes_manifest checks the NodePool CRD already
# during PLAN, but the CRD is only installed by the Karpenter release above, in the same apply.
# helm_release does not check CRDs at plan time.
#
# Destroy order: this release is deleted BEFORE the Karpenter release (depends_on works backwards too),
# but deleting a NodePool does not wait until Karpenter has terminated its EC2 instances.
# So teardown.sh first runs `kubectl delete nodepools --all` and waits until the nodes are gone (md 13.4).
#
# Chart changes: the helm provider sees a change of a LOCAL chart's files only through a new Chart.yaml version.
# So the hash of all its files goes into the values (chartHash, unused by the templates): any edit -> an upgrade.
# ==========================================================================================
locals {
  nodes_chart_dir  = "${path.module}/charts/karpenter-nodes"
  nodes_chart_hash = sha1(join("", [for f in fileset(local.nodes_chart_dir, "**") : filesha1("${local.nodes_chart_dir}/${f}")]))
}

resource "helm_release" "nodes" {
  name      = "karpenter-nodes"
  chart     = local.nodes_chart_dir # a local folder instead of a repository
  namespace = "kube-system"         # only where Helm stores the release; the objects are cluster-wide

  values = [yamlencode({
    chartHash = local.nodes_chart_hash # see above: only to trigger an upgrade

    clusterName    = var.cluster_name
    nodeRoleName   = module.node_role.role_name # node.tf
    amiAlias       = var.node_pool.ami_alias
    dataVolumeSize = "${var.node_pool.data_volume_size_gb}Gi"
    tags           = var.resource_tags # Project, Owner: on the instances and their volumes

    nodePool = {
      capacityTypes         = var.node_pool.capacity_types
      instanceCategories    = var.node_pool.instance_categories
      excludedInstanceSizes = var.node_pool.excluded_instance_sizes
      cpuLimit              = tostring(var.node_pool.cpu_limit)
      memoryLimit           = "${var.node_pool.memory_limit_gi}Gi"
    }
  })]

  depends_on = [
    helm_release.karpenter,                       # the CRDs (NodePool, EC2NodeClass) come with it
    module.node_role,                             # role, policies and EC2_LINUX access entry: new nodes must be able to join (md 8.3)
    aws_ec2_tag.cluster_security_group_discovery, # the EC2NodeClass finds the SG by this tag
  ]
}