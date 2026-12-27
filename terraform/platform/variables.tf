# No defaults on purpose: every value comes from terraform.tfvars.

variable "project_name" {
  description = "Short project name (the same as in terraform/infra/)."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-20 chars: lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "owner" {
  description = "Who owns these resources: a short handle (not an e-mail). The Owner tag on every resource, next to Project; in a shared AWS account it tells whose they are."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,31}$", var.owner))
    error_message = "owner must be 2-32 chars: lowercase letters, digits and hyphens, starting with a letter (a short handle, not an e-mail)."
  }
}

variable "region" {
  description = "AWS region (the same as in terraform/infra/)."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.region))
    error_message = "region must look like an AWS region, e.g. eu-west-1."
  }
}

variable "cluster_name" {
  description = "Name of the EKS cluster created by terraform/infra/ (infra: terraform output -raw cluster_name)."
  type        = string
}

# ---------- AWS Load Balancer Controller ----------
variable "lb_controller_chart_version" {
  description = "aws-load-balancer-controller chart version (helm search repo eks/aws-load-balancer-controller). modules/lb-controller/iam_policy.json must match its APP version."
  type        = string
}

# ---------- Karpenter ----------
variable "enable_karpenter" {
  description = "true = Karpenter launches nodes for the apps. false = only the system managed node group (simpler, cheaper projects)."
  type        = bool
}

variable "karpenter_chart_version" {
  description = "Karpenter chart version, without the v (gh release view --repo aws/karpenter-provider-aws). The controller policies are checked against this version's CloudFormation template."
  type        = string
}

variable "karpenter_node_pool" {
  description = "Karpenter nodes: AMI alias, data volume, capacity types, instance categories, CPU / memory limits of the whole pool."
  type = object({
    ami_alias           = string
    data_volume_size_gb = number
    capacity_types      = list(string)
    instance_categories = list(string)
    cpu_limit           = number
    memory_limit_gi     = number
    # Sizes Karpenter may NOT launch. A medium takes 17 pods (the VPC CNI's limit), and the DaemonSets take about
    # 6 of them: with many small pods per node add "medium" (Timeledger's live test: 14 pods on a medium).
    excluded_instance_sizes = optional(list(string), ["nano", "micro", "small"])
  })
}

# ---------- Gateway API (Envoy Gateway) ----------
variable "envoy_gateway_chart_version" {
  description = "Envoy Gateway chart version, WITH the v (gh release view --repo envoyproxy/gateway), e.g. v1.10.1."
  type        = string
}

variable "gateway" {
  description = "The platform Gateway: its name, and whether its NLB is public (internet-facing) or only inside the VPC (internal)."
  type = object({
    name   = string
    scheme = string
  })

  validation {
    condition     = contains(["internet-facing", "internal"], var.gateway.scheme)
    error_message = "gateway.scheme must be internet-facing or internal."
  }
}

# ---------- Observability (phase 8) ----------
variable "enable_observability" {
  description = "true = Prometheus, Grafana and Alertmanager (kube-prometheus-stack), Loki and Alloy in the monitoring namespace, on Karpenter nodes. Needs enable_karpenter = true."
  type        = bool

  validation {
    condition     = !var.enable_observability || var.enable_karpenter
    error_message = "enable_observability needs enable_karpenter = true: the system nodes have no room for about 10 more pods (t3.medium: at most 17 pods per node)."
  }
}

variable "observability" {
  description = "Chart versions, retention and volume sizes of the observability stack (used only if enable_observability = true)."
  type = object({
    kube_prometheus_stack_chart_version = string
    loki_chart_version                  = string
    alloy_chart_version                 = string
    retention_days                      = number
    prometheus_volume_gi                = number
    loki_volume_gi                      = number
  })

  validation {
    condition     = var.observability.retention_days >= 1 && var.observability.prometheus_volume_gi >= 5 && var.observability.loki_volume_gi >= 5
    error_message = "observability: retention_days must be at least 1, the volumes at least 5 GiB."
  }
}

# ---------- GitOps (phase 9) ----------
variable "enable_gitops" {
  description = "true = Argo CD in the argocd namespace, on Karpenter nodes, syncing the project's applications from gitops.repo_url. Needs enable_karpenter = true."
  type        = bool

  validation {
    condition     = !var.enable_gitops || var.enable_karpenter
    error_message = "enable_gitops needs enable_karpenter = true: the system nodes have no room for the Argo CD pods (t3.medium: at most 17 pods per node)."
  }
}

variable "gitops" {
  description = "Argo CD chart version, the git repo, branch and folder it syncs the project's Application manifests from, and the project's own namespaces no app may deploy into (used only if enable_gitops = true)."
  type = object({
    argo_cd_chart_version = string
    repo_url              = string
    revision              = string
    path                  = string
    # Namespaces a project adds outside the platform (e.g. "external-secrets", installed by the project's own
    # Terraform): denied to every app like the platform's own. Optional: [] when left out.
    extra_denied_namespaces = optional(list(string), [])
  })

  validation {
    condition     = startswith(var.gitops.repo_url, "https://")
    error_message = "gitops.repo_url must be an https:// URL of a PUBLIC repo (a private repo needs credentials: not in the template yet)."
  }

  validation {
    condition     = !startswith(var.gitops.path, "/") && !endswith(var.gitops.path, "/")
    error_message = "gitops.path is relative to the repo root, without a leading or trailing slash, e.g. k8s/apps."
  }
}