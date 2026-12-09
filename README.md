# EKS Platform Template

A reusable, production-style **Amazon EKS platform** built with Terraform, designed as a **GitHub template repository**.
Create a new repo from it, add your application, and deploy it to a ready platform.
Built step by step as a learning and portfolio project, with a focus on **understanding AWS and Kubernetes permissions**.

> **Status:** work in progress. See the roadmap below.

## What the platform includes

- **Infrastructure as Code:** Terraform with remote state in S3, split into separate roots and reusable modules
- **EKS access the modern way:** access entries instead of the `aws-auth` ConfigMap
- **Least-privilege pod permissions:** EKS Pod Identity for every component that calls AWS
- **Platform add-ons:** AWS Load Balancer Controller, Karpenter, Gateway API, EBS CSI driver
- **Keyless CI/CD:** GitHub Actions with OIDC federation (no long-lived AWS keys)

## Repository structure

```text
infra/bootstrap/   S3 bucket for the Terraform remote state
infra/             VPC, EKS cluster, node groups, IAM, access entries, ECR
platform/          In-cluster add-ons (Helm): LB Controller, Karpenter, Gateway API
apps/              Empty in the template: your application goes here
k8s/               Empty in the template: your application's Kubernetes manifests
.github/workflows/ CI/CD pipelines
docs/              Learning notes: the "why" behind the design
```

## Using this template

> Detailed steps will be added as the phases are completed.

1. Click **Use this template** (or `gh repo create <name> --public --template SziNo/eks-platform-template`).
2. Set your own values in `*.tfvars` files (project name, region, GitHub repo name). See the `*.tfvars.example` files.
3. Repository settings are **not** copied: set up the branch ruleset, Actions variables and environments again.

## Roadmap

- [ ] **Phase 0:** repository and Terraform remote state
- [ ] **Phase 1:** network (VPC, subnets across AZs, NAT)
- [ ] **Phase 2:** EKS cluster, managed node group, access entries
- [ ] **Phase 3:** EKS add-ons and Pod Identity
- [ ] **Phase 4:** ECR and GitHub OIDC
- [ ] **Phase 5:** platform: AWS Load Balancer Controller, Karpenter, Gateway API
- [ ] **Phase 6:** Terraform CI/CD (plan on pull requests, apply with approval)

## Projects built from this template

- _Coming soon:_ MERN helpdesk (React, Express, MongoDB)

## Security notes

This repository is public by design. No secrets, state files or real variable values are committed:
Terraform state lives in S3, real values come from git-ignored `*.tfvars` files, and CI uses short-lived
credentials through OIDC.

## Learning notes

The design decisions and the theory behind them are in [docs/notes.md](docs/notes.md).
