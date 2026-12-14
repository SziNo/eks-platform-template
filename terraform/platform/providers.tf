provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = var.project_name
      Owner     = var.owner # whose resources these are (a shared AWS account)
      ManagedBy = "terraform"
      Component = "platform"
    }
  }
}

# ==========================================================================================
# How Terraform logs in to the cluster (the reason why terraform/platform/ is a separate root).
# The cluster is looked up by NAME: it must already exist (created by terraform/infra/). Until terraform/infra/ is applied,
# this root can only be checked with `terraform validate`, not with `plan`.
# ==========================================================================================
data "aws_eks_cluster" "this" {
  name = var.cluster_name
}

locals {
  # The same login as kubectl on my machine (md 7.1): every request gets a fresh token from
  # `aws eks get-token`, made from the CURRENT AWS identity (me locally, the CI apply role in CI).
  # No stored token or kubeconfig file. The identity needs an access entry (terraform/infra/access.tf).
  cluster_auth = {
    host                   = data.aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data) # trust the API server's TLS cert
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region]
    }
  }
}

provider "kubernetes" {
  host                   = local.cluster_auth.host
  cluster_ca_certificate = local.cluster_auth.cluster_ca_certificate

  exec {
    api_version = local.cluster_auth.exec.api_version
    command     = local.cluster_auth.exec.command
    args        = local.cluster_auth.exec.args
  }
}

# helm provider 3.x: `kubernetes` is an attribute (object), not a block
provider "helm" {
  kubernetes = local.cluster_auth
}