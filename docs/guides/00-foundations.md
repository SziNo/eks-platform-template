# Foundations: the basic words, for someone who has never seen any of this

> **For whom:** you know how to use a computer and maybe a little programming, but "VPC", "pod", "Terraform state" or
> "GitOps" mean nothing yet. This page explains every basic idea the other guides take for granted, in plain words,
> each with a real example from this platform and from the projects built on it. Read it once from top to bottom
> (about an hour); later, look words up in the [glossary](glossary.md).
>
> **After this page:** the learning path, [docs/README.md](../README.md), then the guides from
> [infrastructure/00-big-picture.md](infrastructure/00-big-picture.md). How each project used the platform, part by
> part: [the projects as examples](the-projects-as-examples.md).

## The whole thing in one story

Someone orders a pizza on **Dishpatch**, the food delivery project built on this platform. What happens:

1. Their browser asks `https://<something>.cloudfront.net` for the page. **CloudFront**, Amazon's network of servers
   around the world, answers with the page's files, which it keeps in a private **S3 bucket** (a storage place for
   files).
2. The page calls `/api/orders`. CloudFront passes that call on, through a private door, into the project's own
   private network in Amazon's cloud (a **VPC**). Nobody on the internet can reach that network directly.
3. Inside, a **load balancer** hands the call to **Envoy Gateway**, which reads the path (`/api/...`) and sends it to
   one of the **pods** running the `api` program. A pod is one running copy of a program, packed in a **container**.
4. The pods run on **nodes**: rented virtual machines (EC2 instances). **Kubernetes** decides which pod runs on which
   node, restarts a pod that crashes, and keeps the number of copies that was asked for. Amazon runs Kubernetes'
   brain for us: that is **EKS**.
5. The `api` saves the order in a **PostgreSQL** database that Amazon runs (**RDS**), and puts a message on a queue
   (**SQS**) for the kitchen. The `kitchen-worker` pod takes it from there, then the `dispatch-worker` finds a courier.
6. Every pod's output goes to **Loki** (logs), its numbers to **Prometheus** (metrics), and the path of the request
   through the services to **Tempo** (traces). **Grafana** shows all three. If something looks wrong for long enough,
   an **alert** fires.
7. How did all of it get there? Nobody clicked in the AWS console. **Terraform** code created the network, the
   cluster, the database, the queues; **Helm** charts installed the tools inside the cluster; and the application
   itself was deployed by **Argo CD**, which copies what is written in the **git** repository into the cluster
   (**GitOps**). A new version starts with a merged **pull request**; **GitHub Actions** builds it.

Every bold word above is explained in the sections below.

## 1. The cloud and AWS

**The cloud** means renting computers, storage and ready-made services by the hour from a provider, instead of
buying machines. **AWS** (Amazon Web Services) is the biggest provider; Azure and Google Cloud are the others.

| Word                    | Plain meaning                                                                                     | Here                                                                      |
| ----------------------- | ------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------- |
| **account**             | your space at AWS: everything you create belongs to it, and it gets the bill                      | one learning account, shared with other students (so: tags and prefixes)  |
| **region**              | a city where AWS has data centers; your resources live in one                                     | `eu-west-1` (Ireland), set in every root's `terraform.tfvars`             |
| **availability zone**   | one data center (group) inside a region; spreading over several survives the loss of one          | three: `eu-west-1a`, `b`, `c` (the subnets, guide 02)                     |
| **resource**            | one thing you created: a machine, a bucket, a database, a role                                    | dozens for the platform alone                                             |
| **tag**                 | a label (key = value) on a resource: who owns it, which project                                   | `Project` and `Owner` on everything (guide 00, "The same two tags")       |
| **console / CLI / API** | three ways to talk to AWS: the website, the `aws` command, and the HTTP calls both use underneath | we use the CLI and Terraform; the console only to look                    |
| **pay as you go**       | most things cost per hour or per request, even when nobody uses them                              | the platform costs about 0.3 USD an hour, so it is torn down the same day |

**Example:** Feedback's whole live test (build, 4000 items tagged by the model, a load test, teardown) cost 1.59 USD,
because nothing was left running overnight. `scripts/cost-estimate.sh` says the hourly price before you build;
`scripts/leftovers.sh` checks that nothing paid is left after.

## 2. The network

Computers find each other by **IP address** (`10.0.12.7`). A block of addresses is written as a **CIDR**:
`10.0.0.0/16` means "every address starting with `10.0.`" (65,536 of them).

| Word                         | Plain meaning                                                                                                 | Here                                                                           |
| ---------------------------- | ------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| **VPC**                      | your own private network inside AWS; nothing gets in unless you open a way                                    | one per project, `terraform/infra` (guide 02)                                  |
| **subnet**                   | a slice of the VPC in one availability zone                                                                   | three public and three private                                                 |
| **public / private subnet**  | a public one has a route to the internet both ways; a private one has none from the outside                   | nodes, pods and databases live in the private ones                             |
| **internet gateway**         | the VPC's door to the internet, for the public subnets                                                        | one                                                                            |
| **NAT gateway**              | lets machines in private subnets call _out_ (download an image) while nobody can call _in_                    | one (cheap) or three (survives a zone outage); the most expensive network part |
| **security group**           | a firewall around one resource: which ports, from where                                                       | a project's database accepts connections only from inside its VPC              |
| **load balancer** (NLB, ALB) | one address in front of many copies of a program; spreads the calls, skips the broken ones                    | an **internal** NLB in front of Envoy Gateway (guide 06, 08)                   |
| **DNS**                      | turns a name (`example.com`) into an IP address                                                               | CloudFront gives each project a `*.cloudfront.net` name                        |
| **CDN** (CloudFront)         | servers near the users that keep copies of files and pass the rest on                                         | serves the page from S3, passes `/api/*` into the VPC                          |
| **VPC origin**               | CloudFront reaching a load balancer _inside_ a private network, so that load balancer needs no public address | all four projects (guide 08, "How traffic gets in")                            |

**Example:** in Helpdesk, Feedback, Timeledger and Dishpatch the API has **no public address at all**: the only way
in is CloudFront, through a VPC origin, to an internal load balancer. Someone who finds the load balancer's name still
cannot call it from the internet.

## 3. Identity: who may do what

Every call to AWS is made **by someone** and is checked against **what that someone may do**. Most problems in a
cloud platform are a wrong answer to the question: _who is calling whom, with which identity?_

| Word                | Plain meaning                                                                                                 | Here                                                                          |
| ------------------- | ------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------- |
| **IAM**             | AWS's system of identities and permissions                                                                    | everywhere; the theory is `docs/eks-jogosultsagok.md` (Hungarian), md 4       |
| **IAM user**        | a person (or a program) with a long-lived password or keys                                                    | only you, on your machine                                                     |
| **IAM role**        | an identity nobody owns; someone _assumes_ it and gets short-lived keys (minutes to hours)                    | every program here uses a role, never stored keys                             |
| **policy**          | a JSON document: which actions on which resources are allowed                                                 | e.g. "read the secret `feedback-insights/db`"                                 |
| **trust policy**    | on a role: who may assume it                                                                                  | "the GitHub workflow of this repository, on `main`" (guide 05)                |
| **least privilege** | give only what is needed, nothing more                                                                        | the CI's plan role can only read                                              |
| **OIDC**            | a standard way for one system to prove to another who it is, with a signed token                              | GitHub Actions proves "I am this repo" to AWS: no AWS keys in GitHub          |
| **Pod Identity**    | EKS gives a pod a role through its ServiceAccount, so the pod's program gets AWS keys with no secret anywhere | Karpenter, the LB Controller, External Secrets, the projects' apps (guide 04) |
| **Kubernetes RBAC** | the same idea inside the cluster: who may read or change which Kubernetes objects                             | Argo CD may not deploy into the platform's own namespaces (guide 10)          |

**Example:** Feedback's `worker` pod calls the AI model (Amazon Bedrock). It has no key: its ServiceAccount is linked
by Pod Identity to a role whose policy allows `bedrock:InvokeModel` on one model and nothing else. If someone stole
the container image, they would find no secret in it.

## 4. Containers and images

A program needs its code, a runtime (Python, Java, .NET) and libraries of the right versions. A **container image**
packs all of that into one file-like bundle, so it runs the same on your laptop and in the cloud.

| Word                        | Plain meaning                                                                     | Here                                                                      |
| --------------------------- | --------------------------------------------------------------------------------- | ------------------------------------------------------------------------- |
| **image**                   | the bundle: a program and everything it needs, read-only                          | `ghcr.io/szino/dishpatch-cloud-native/api:<git sha>`                      |
| **container**               | one running copy of an image                                                      | inside every pod                                                          |
| **Dockerfile**              | the recipe that builds an image, step by step                                     | `apps/*/Dockerfile` in every project                                      |
| **registry**                | a server that stores images; clusters pull from it                                | ECR (AWS's, guide 05) or GHCR (GitHub's)                                  |
| **tag**                     | the version label of an image                                                     | the git commit's id (sha), so you always know which code runs             |
| **Docker / Docker Compose** | tools to build and run containers on one machine; Compose starts several together | every project runs locally with `docker compose up` before it goes to AWS |

**Example:** Helpdesk pushes its images to **ECR** in the same AWS account; Feedback, Timeledger and Dishpatch push to
**GHCR** and need no ECR at all (one less thing to pay for and to give permissions to).

## 5. Kubernetes

**Kubernetes** (k8s) runs containers on a group of machines and keeps them in the state you asked for: "three copies
of the api, each with half a CPU". If a copy crashes, it starts a new one; if a machine dies, it moves the copies.
You never say "start this"; you write down **what you want** (a YAML file) and Kubernetes makes it so. That is called
**declarative**, and the same idea comes back in Terraform and GitOps.

| Word                      | Plain meaning                                                                                     | Example (Dishpatch, `k8s/apps/dishpatch/`)                               |
| ------------------------- | ------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------ |
| **cluster**               | the whole thing: the brain plus the machines                                                      | `dishpatch-eks`                                                          |
| **control plane**         | the brain: the API server you talk to, and the parts that decide                                  | run by Amazon (that is what **EKS** sells)                               |
| **node**                  | one machine (an EC2 instance) that runs pods                                                      | two system nodes, plus what Karpenter adds                               |
| **pod**                   | the smallest unit: one or a few containers that live and die together                             | one `api` pod                                                            |
| **Deployment**            | "keep N copies of this pod running"; replaces them one by one on a new version (a rolling update) | `api.yaml`, `kitchen-worker.yaml`                                        |
| **Service**               | one stable name and address for a group of pods                                                   | `api` (the other services call `http://api`)                             |
| **Gateway, HTTPRoute**    | the way in from outside: which path goes to which Service                                         | `/api` → the `api` Service (guide 08)                                    |
| **namespace**             | a folder for objects, with its own permissions                                                    | `dishpatch`; the platform's tools in `monitoring`, `argocd`...           |
| **ConfigMap / Secret**    | settings and secrets handed to pods as files or environment variables                             | the faults ConfigMap that switches incidents on                          |
| **ServiceAccount**        | a pod's identity inside the cluster (and, with Pod Identity, in AWS)                              | `serviceaccounts.yaml`: one per service                                  |
| **Job / CronJob**         | a pod that runs once to the end / on a schedule                                                   | `migrate-job.yaml` (the database migration), `sales-report-cronjob.yaml` |
| **requests / limits**     | how much CPU and memory a pod is promised / may use at most; over the memory limit it is killed   | a memory leak ends in `OOMKilled` at the limit                           |
| **probes**                | Kubernetes asks the pod "are you alive? ready?"; a pod that is not ready gets no traffic          | every Deployment                                                         |
| **HPA**                   | adds or removes pod copies by load (CPU)                                                          | Feedback's and Timeledger's API: 2 to 6 copies (guide 13)                |
| **Karpenter**             | adds or removes _nodes_ when pods do not fit or machines sit empty                                | Timeledger's load test: 2 nodes to 4 and back (guide 07)                 |
| **operator / controller** | a program in the cluster that watches some objects and acts on AWS or Kubernetes                  | the LB Controller makes load balancers, External Secrets copies secrets  |
| **CRD**                   | a new kind of object a controller adds to Kubernetes                                              | `NodePool` (Karpenter), `Application` (Argo CD), `ExternalSecret`        |
| **kubectl**               | the command to talk to a cluster                                                                  | `kubectl -n dishpatch get pods`                                          |

## 6. Packaging for Kubernetes: Helm and Kustomize

A real tool (Prometheus, Argo CD) is dozens of Kubernetes objects. Two ways to manage that, both used here:

- **Helm** packs them into a **chart** with settings (**values**); you install a chart with your values. Here,
  Terraform installs the platform's charts (guide 12), e.g. `kube-prometheus-stack` for Prometheus and Grafana.
- **Kustomize** takes plain YAML files and patches them: change the image tag, add a label. The projects' apps are
  plain YAML plus a `kustomization.yaml`; the deploy bot changes only the `newTag:` lines there (ci-cd 05).

## 7. Infrastructure as code: Terraform

Instead of clicking in the console, you **describe** the resources in files, and a tool creates, changes or deletes
them to match. The files are code: reviewed in a pull request, kept in git, repeatable.

| Word                       | Plain meaning                                                                                          | Here                                                              |
| -------------------------- | ------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------- |
| **Terraform**              | the tool (OpenTofu is its open-source twin)                                                            | every AWS resource and every chart of the platform                |
| **provider**               | the plugin that knows one system's API                                                                 | `aws`, `kubernetes`, `helm`                                       |
| **resource / data source** | something Terraform creates / something it only looks up                                               | `aws_vpc` / `data "aws_eks_cluster"`                              |
| **variable, tfvars**       | the settings of a root, and the file that sets them (never in git: it holds your account's values)     | `terraform.tfvars`, from `terraform.tfvars.example`               |
| **output**                 | a value a root hands out after apply                                                                   | `cluster_name`, a project's `frontend_url`                        |
| **module**                 | a reusable folder of Terraform code                                                                    | `terraform/modules/node-role`                                     |
| **root**                   | a folder you run Terraform in, with its own state                                                      | `bootstrap`, `infra`, `platform`, `account` (+ a project's `app`) |
| **state**                  | Terraform's memory of what it created; lose it and Terraform forgets the resources (they keep costing) | in an S3 bucket (guide 01), never in git                          |
| **plan / apply / destroy** | show what would change / do it / delete everything of the root                                         | `apply-all.sh` and `teardown.sh` run them in the right order      |

**Example:** a project adds one root, `terraform/app`, for its own AWS parts: Dishpatch's database, queues, cache and
CloudFront live there; the platform's roots stay as the template made them.

## 8. Git and GitHub

| Word                      | Plain meaning                                                                                          | Here                                                                                                      |
| ------------------------- | ------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------- |
| **repository (repo)**     | a project's files with their whole history                                                             | this template, and one repo per project                                                                   |
| **commit**                | one saved change, with a message and an id (sha)                                                       | the sha becomes the image tag                                                                             |
| **branch**                | a line of work beside `main`                                                                           | `final-docs`, `merge-eks-final`                                                                           |
| **pull request (PR)**     | "please merge my branch": the place for review and automatic checks                                    | every change, even a one-line fix                                                                         |
| **squash / merge commit** | merge a PR as one new commit / keep its commits and join the histories                                 | own work squashed; the AIOps template and Dishpatch merge their template's updates, so git remembers them |
| **upstream**              | the repository yours was copied from, to pull its later fixes                                          | EKS template → AIOps template → Dishpatch                                                                 |
| **checks, ruleset**       | the tests that must pass, and the rules of `main` (no direct push, checks required, branch up to date) | `.github/workflows/`, `scripts/github-setup.sh`                                                           |
| **Dependabot**            | a GitHub bot that opens PRs to update libraries and warns about known vulnerabilities                  | `.github/dependabot.yml`                                                                                  |

**Example:** a fix found in Dishpatch (the teardown waiting on a leftover network interface) was made in the EKS
template first, then merged into the AIOps template, then into Dishpatch. Helpdesk, Feedback and Timeledger were made
with "Use this template", which copies the files without the history, so they take the same fix as a patch:
[how](the-projects-as-examples.md#taking-the-templates-later-changes).

## 9. CI/CD and GitOps

- **CI** (continuous integration): every pull request is built and tested automatically. Here: **GitHub Actions**
  workflows (`.github/workflows/`), run on GitHub's machines (**runners**).
- **CD** (continuous delivery/deployment): a merged change reaches the environment automatically.
- **Push deploy:** the pipeline itself changes the cluster (it needs a key or a role with rights on the cluster).
  Helpdesk does this, from inside the VPC with AWS CodeBuild, so the cluster's API stays closed.
- **GitOps (pull deploy):** git is the single truth; a program **inside** the cluster, **Argo CD**, watches the repo
  and copies it into the cluster. The pipeline only builds an image and writes its tag into git (through the deploy
  bot's PR); it never touches the cluster. Feedback, Timeledger and Dishpatch work this way. A rollback is a
  `git revert` (Timeledger's live test did one).

Which to choose, with examples: [ci-cd/04-push-vs-gitops.md](ci-cd/04-push-vs-gitops.md).

## 10. Observability: seeing what happens inside

| Word             | Plain meaning                                                                       | Here                                                                  |
| ---------------- | ----------------------------------------------------------------------------------- | --------------------------------------------------------------------- |
| **metric**       | a number over time: requests per second, errors, memory                             | Prometheus (guide 09)                                                 |
| **log**          | a line of text a program writes about one event                                     | Alloy collects every container's output into Loki                     |
| **trace, span**  | the path of one request through the services; each step is a span with its duration | Tempo, with Beyla (AIOps template); one trace per Dishpatch order     |
| **dashboard**    | a page of charts                                                                    | Grafana; each project ships its own dashboard in git                  |
| **alert rule**   | "if this is true for 5 minutes, fire"                                               | `PrometheusRule` objects; Timeledger caused one on purpose to test it |
| **Alertmanager** | groups alerts and sends them somewhere (mail, Slack, a webhook)                     | in the AIOps template, to the analyzer                                |
| **SLO**          | a promise in numbers: "99% of orders paid within 10 seconds"                        | Dishpatch's `prometheusrule-slo.yaml`                                 |

The three kinds and why all three are needed: the AIOps template's guide 08, first section.

## 11. The managed services the projects use

"Managed" means AWS runs it (patches, backups, failover); you only use it.

| Service                           | What it is                                                          | Used by                                                        |
| --------------------------------- | ------------------------------------------------------------------- | -------------------------------------------------------------- |
| **S3**                            | file storage (buckets of objects)                                   | Terraform state; every project's frontend                      |
| **CloudFront**                    | the CDN, and the one way in                                         | all four projects                                              |
| **RDS**                           | a managed relational database                                       | PostgreSQL: Helpdesk, Timeledger, Dishpatch; MySQL: Feedback   |
| **Secrets Manager**               | stores passwords; **External Secrets** copies them into the cluster | all four projects                                              |
| **SQS** (and a dead-letter queue) | a message queue; a message that keeps failing goes to the DLQ       | Feedback (items to tag), Dishpatch (kitchen, dispatch, status) |
| **ElastiCache (Valkey)**          | an in-memory cache (Redis-compatible)                               | Dishpatch                                                      |
| **Cognito**                       | sign-in as a service: users, passwords, tokens                      | Timeledger (with the tenant in the token), Dishpatch           |
| **Bedrock**                       | AI models as a service, called by API                               | Feedback (tagging), the AIOps analyzer (diagnoses)             |
| **Lambda**                        | a function that runs on an event, with no server                    | the cost guardian; Timeledger's token hook                     |

## 12. What it costs, and why everything is torn down

What costs money while it runs: the **EKS control plane** (about 0.10 USD an hour), the **nodes**, the **NAT
gateway(s)**, a **database**, a **cache**, **load balancers**. Almost nothing costs money when it is deleted, except
what you forgot. So every live test here ends the same day with `scripts/teardown.sh` and `scripts/leftovers.sh`, and
the optional cost guardian (guide 11) mails you if something stays. Know the numbers before an interview: guide 11 and
the README's cost section.

## Where to go from here

1. Test yourself: the [check questions](questions/check-questions.md), topic 17 ("The basics").
2. The learning path, [docs/README.md](../README.md), from Stage 0.
3. When a word stops you: the [glossary](glossary.md).
4. To see the ideas in real applications: [the projects as examples](the-projects-as-examples.md).
