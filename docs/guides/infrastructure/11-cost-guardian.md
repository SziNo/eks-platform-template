# 11. The cost guardian

## The problem

An EKS test environment costs about 0.3-0.5 USD an hour, depending on the switches (`./scripts/cost-estimate.sh`,
measured in live test 2). Forgotten for a weekend, it is 15-25 USD; an interrupted teardown can leave NAT gateways or volumes running
for weeks. The cost guardian is a safety net that warns **exactly when the environment is gone, or should be**. So it
cannot live inside the environment: it is a separate root with its own life cycle, set up once and left running.

It works in an own AWS account and in a member account of an Organization (a shared learning or company account),
where some cost features are not available: one variable, `cost_scope`, switches between the two.

## The pieces

| Piece                        | Where (`terraform/account/`)              | Role                                                        | Switch                   |
| ---------------------------- | ----------------------------------------- | ----------------------------------------------------------- | ------------------------ |
| `cost_scope`, tag activation | `main.tf`                                 | what "the project's costs" are: the tag or the region       | `cost_scope`             |
| SNS topic + e-mail           | `main.tf`                                 | the alert channel of the two functions                      | (derived)                |
| 1. budget                    | `budget.tf`                               | monthly limit; mails at 50, 80, 100 % and a forecast        | `enable_budget`          |
| 2. anomaly detection         | `anomaly.tf`                              | a daily mail if costs are unusually high                    | `enable_anomaly_monitor` |
| 3. leftover check            | `leftover.tf`, `lambda/leftover_check.py` | hourly: a forgotten cluster, or leftovers without one       | `enable_leftover_check`  |
| 4. AI summary                | `ai_summary.tf`, `lambda/cost_summary.py` | weekly: two weeks of costs, summarized by a Bedrock model   | `enable_cost_ai_summary` |
| a function on a schedule     | `modules/scheduled-lambda/`               | function + its role + log group + schedule + scheduler role | –                        |
| the script                   | `scripts/cost-guardian.sh`                | `plan`, `apply`, `test`, `destroy`                          | –                        |
| the state                    | `terraform/account/terraform.tfstate`     | **local**: the teardown deletes the state bucket            | –                        |

## The picture

```mermaid
flowchart TB
    subgraph BILL["billing data (hours late)"]
        BUD["1. AWS Budgets"] -- e-mail --> MAIL
        ANO["2. Cost Anomaly Detection"] -- e-mail --> MAIL
    end
    subgraph LIVE["what runs now"]
        S1["EventBridge Scheduler<br/>rate(1 hour)"] -- "scheduler role:<br/>InvokeFunction on ONE function" --> L1["3. leftover check<br/>(Lambda)"]
        S2["EventBridge Scheduler<br/>Mondays 07:00 UTC"] --> L2["4. AI summary<br/>(Lambda)"]
        L1 -- "function role: Describe*" --> AWS["EC2 · EKS · ELB"]
        L2 -- "ce:GetCostAndUsage" --> CE["Cost Explorer"]
        L2 -- "bedrock:InvokeModel" --> BR["Bedrock model"]
        L1 & L2 -- "sns:Publish" --> SNS["SNS topic"] --> MAIL
    end
    MAIL((your e-mail))
```

## The code

### One switch for two kinds of account

`main.tf`

```hcl
locals {
  name       = "${var.project_name}-cost-guardian"
  cluster    = "${var.project_name}-eks"
  need_topic = var.enable_leftover_check || var.enable_cost_ai_summary   # only the functions use SNS
  use_tags   = var.cost_scope == "tag"
}

# "tag": the Project and Owner tags become usable in cost data
resource "aws_ce_cost_allocation_tag" "this" {
  for_each = local.use_tags ? toset(["Project", "Owner"]) : toset([])
  tag_key  = each.key
  status   = "Active"
}

resource "aws_sns_topic" "alerts" {
  count = local.need_topic ? 1 : 0
  name  = local.name
}

resource "aws_sns_topic_subscription" "email" {
  count     = local.need_topic ? 1 : 0
  topic_arn = aws_sns_topic.alerts[0].arn
  protocol  = "email"
  endpoint  = var.notification_email        # git-ignored tfvars; the variable is sensitive
}
```

| Part           | `cost_scope = "tag"` (own account, or the Organization's management account) | `"region"` (member account)                         |
| -------------- | ---------------------------------------------------------------------------- | --------------------------------------------------- |
| tag activation | `Project`, `Owner`                                                           | not possible: "Linked account doesn't have access"  |
| budget         | `TagKeyValue = user:Project$<project>`                                       | `Region = <region>`                                 |
| anomaly        | a `CUSTOM` monitor of the project                                            | account-wide only: leave it off in a shared account |
| AI summary     | Cost Explorer filtered by the tag                                            | filtered by the region                              |

- **One switch, not one per part:** the reason is the account. Separate switches could disagree, and nobody would notice.
- **A tag can be activated only after it appeared in the billing data** (a resource has carried it, up to a day), and
  it counts only from then on.
- **The region is an approximation:** in a shared account someone else may use "your" region (a 0.0004 USD line of
  `AWS Payment Cryptography` showed up). Only the tag is exact.
- **The e-mail subscription** stays `PendingConfirmation` until you click the link AWS sends: nobody may subscribe a
  stranger's address. Every destroy removes it.
- **`need_topic`:** a derived switch. With `count`, the topic is a list: every reference is `aws_sns_topic.alerts[0]`.

### 1. The budget

`budget.tf`

```hcl
locals {
  budget_filter = local.use_tags ? {
    name   = "TagKeyValue"
    values = ["user:Project$${var.project_name}"]      # $$ = a literal $ in HCL
  } : {
    name   = "Region"
    values = [var.region]
  }
  budget_alerts = {
    "actual-50"      = { percent = 50,  type = "ACTUAL" }
    "actual-80"      = { percent = 80,  type = "ACTUAL" }
    "actual-100"     = { percent = 100, type = "ACTUAL" }
    "forecasted-100" = { percent = 100, type = "FORECASTED" }
  }
}

resource "aws_budgets_budget" "monthly" {
  count        = var.enable_budget ? 1 : 0
  name         = "${local.name}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)   # the API wants text
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = local.budget_filter.name
    values = local.budget_filter.values
  }

  dynamic "notification" {
    for_each = local.budget_alerts
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value.percent
      threshold_type             = "PERCENTAGE"
      notification_type          = notification.value.type
      subscriber_email_addresses = [var.notification_email]   # directly, no SNS
    }
  }
}
```

- **`ACTUAL` vs `FORECASTED`:** what was spent so far vs where the month ends at this pace. Limit 20 USD, day 3, 6 USD
  spent: actual = 30 % (no mail), forecast ≈ 60 USD → the 100 % forecast alert on day 3. The forecast needs about five
  weeks of history.
- **`dynamic "notification"`:** one block per map entry; a new alert is one new line.
- Budgets work on billing data: **hours** late. The leftover check is the fast one.

### 2. Anomaly detection

`anomaly.tf`

```hcl
resource "aws_ce_anomaly_monitor" "this" {
  count             = var.enable_anomaly_monitor ? 1 : 0
  name              = "${local.name}-${local.use_tags ? "project" : "services"}"
  monitor_type      = local.use_tags ? "CUSTOM" : "DIMENSIONAL"
  monitor_dimension = local.use_tags ? null : "SERVICE"
  monitor_specification = local.use_tags ? jsonencode({
    Tags = { Key = "Project", Values = [var.project_name], MatchOptions = ["EQUALS"] }
  }) : null
}

resource "aws_ce_anomaly_subscription" "daily" {
  count            = var.enable_anomaly_monitor ? 1 : 0
  frequency        = "DAILY"                          # by e-mail; IMMEDIATE needs SNS
  monitor_arn_list = [aws_ce_anomaly_monitor.this[0].arn]
  subscriber {
    type    = "EMAIL"
    address = var.notification_email
  }
  threshold_expression {
    dimension {
      key           = "ANOMALY_TOTAL_IMPACT_ABSOLUTE"
      match_options = ["GREATER_THAN_OR_EQUAL"]
      values        = [tostring(var.anomaly_threshold_usd)]   # no mail for 30 cents
    }
  }
}
```

- **A monitor cannot watch a region**, only a tag, a cost category or an account. In a member account it would be the
  whole account's: everyone's anomalies in your inbox (**alert fatigue**: an alert is worth something only if every one
  of them deserves attention), and it takes the account's only "every service" monitor.
- `null` for the argument the other monitor type does not accept.

### The building block: a function on a schedule

`modules/scheduled-lambda/main.tf` (shortened)

```hcl
data "archive_file" "code" {
  type        = "zip"
  source_file = var.source_file
  output_path = "${path.module}/.build/${var.name}.zip"     # git-ignored, made by every plan
}

resource "aws_cloudwatch_log_group" "this" {
  name              = "/aws/lambda/${var.name}"             # the name Lambda writes to
  retention_in_days = 14
}

# --- the FUNCTION's role: what the code may do ---
data "aws_iam_policy_document" "trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}
resource "aws_iam_role" "function" {
  name               = var.name
  assume_role_policy = data.aws_iam_policy_document.trust.json
}
resource "aws_iam_role_policy" "function" {
  role   = aws_iam_role.function.id
  policy = var.policy_json                                    # each caller's own rights
}
resource "aws_iam_role_policy" "logs" {                       # only its OWN log group
  role   = aws_iam_role.function.id
  policy = data.aws_iam_policy_document.logs.json             # logs:CreateLogStream, PutLogEvents on <log group>:*
}

resource "aws_lambda_function" "this" {
  function_name    = var.name
  role             = aws_iam_role.function.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]                                # Graviton: cheaper per second
  handler          = var.handler                              # "leftover_check.handler" = file.function
  filename         = data.archive_file.code.output_path
  source_code_hash = data.archive_file.code.output_base64sha256   # a code change = a new upload
  timeout          = var.timeout
  environment { variables = var.environment }
  depends_on = [aws_cloudwatch_log_group.this, aws_iam_role_policy.logs]
}

# --- the SCHEDULER's role: it may only start this one function ---
data "aws_iam_policy_document" "scheduler_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]   # the confused deputy protection
    }
  }
}
data "aws_iam_policy_document" "invoke" {
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.this.arn]                   # this one function
  }
}

resource "aws_scheduler_schedule" "this" {
  name                = var.name
  schedule_expression = var.schedule_expression
  flexible_time_window { mode = "OFF" }
  target {
    arn      = aws_lambda_function.this.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({ source = "schedule" })
  }
}
```

- **Two identities, two roles** (md 18.1): the function's (its job) and the scheduler's (start this function, nothing
  else). One shared role would give the scheduler every right of the function.
- **The confused deputy** (md 18.2): `scheduler.amazonaws.com` works for every AWS customer. `aws:SourceAccount` says
  it may assume this role only on behalf of **our** account's schedules.
- **The log group by Terraform:** created by Lambda it would "never expire", and survive the destroy.
- **One `.py`, boto3 only:** boto3 is in the Lambda runtime, nothing to package. `source_code_hash` makes Terraform
  notice a code change.
- 8 resources per function; written once, used twice.

### 3. The leftover check

`leftover.tf`

```hcl
data "aws_iam_policy_document" "leftover" {
  count = var.enable_leftover_check ? 1 : 0
  statement {
    sid = "ReadRunningResources"
    actions = [
      "ec2:DescribeInstances", "ec2:DescribeNatGateways", "ec2:DescribeAddresses", "ec2:DescribeVolumes",
      "elasticloadbalancing:DescribeLoadBalancers", "elasticloadbalancing:DescribeTags", "eks:ListClusters",
    ]
    resources = ["*"]                                  # Describe calls cannot be limited to resources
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
  source              = "./modules/scheduled-lambda"
  count               = var.enable_leftover_check ? 1 : 0
  name                = "${local.name}-leftovers"
  source_file         = "${path.module}/lambda/leftover_check.py"
  handler             = "leftover_check.handler"
  policy_json         = data.aws_iam_policy_document.leftover[0].json
  timeout             = 60
  schedule_expression = "rate(1 hour)"
  environment = {
    PROJECT       = var.project_name
    OWNER         = var.owner
    CLUSTER       = local.cluster
    MAX_HOURS     = tostring(var.leftover_max_hours)
    GRACE_MINUTES = "60"
    TOPIC_ARN     = aws_sns_topic.alerts[0].arn
  }
}
```

`lambda/leftover_check.py` (the decision)

```python
clusters = our_clusters(eks)                    # our cluster(s) and their age in hours
resources = billed_resources(ec2, elbv2)        # instances, NAT gateways, Elastic IPs, volumes, load balancers
                                                # with OUR Project + Owner tags (or EKS's own eks:cluster-name)
if clusters:
    old = [(name, age) for name, age in clusters if age > MAX_HOURS]
    if old:   # a forgotten teardown
        subject = f"[{PROJECT}] the cluster runs longer than {MAX_HOURS:g} hours"
else:
    leftovers = [r for r in resources if r[2] is None or r[2] * 60 > GRACE_MINUTES]
    if leftovers:   # an interrupted teardown
        subject = f"[{PROJECT}] {len(leftovers)} billed resources left without a cluster"
```

- **It looks at what runs**, not at the bill (a day late): it reacts within an hour.
- **Our tags only:** in a shared account it never reports anybody else's resources.
- **The grace period:** `apply-all.sh` creates the NAT gateways **before** the cluster; a run in that window would be
  a false alarm, so resources without a cluster are reported only after 60 minutes.
- **Load balancers through `describe-load-balancers` + `describe-tags`,** not the tagging API: that one still lists
  deleted resources for minutes (live test 1).
- **Why not a scheduled GitHub workflow:** the teardown switches CI off, so it would not run exactly when needed.

### 4. The AI summary

What the model gets: the table, and what the platform already does (spot Karpenter nodes, a teardown after every
test, the budget), so it does not advise those; it gives a saving idea only if the table shows a reason. With
`cost_scope = "region"` the numbers are the whole region's: the account's other projects are in them, and in a shared
account other people's costs too. The third project's mail had a 0.18 USD Bedrock line: Cost Explorer by day showed it
on 2026-12-20 and 2026-12-23, before that project's test (its own Bedrock use: 0.00005 USD). The prompt says so, and the
mail has a "Scope:" line.

`ai_summary.tf` (the policy)

```hcl
locals {
  # "eu.anthropic.claude-haiku-4-5-..." -> "anthropic.claude-haiku-4-5-..."
  bedrock_base_model = replace(var.bedrock_model_id, "/^(eu|us|apac|global)\\./", "")
  bedrock_is_profile = local.bedrock_base_model != var.bedrock_model_id
}

data "aws_iam_policy_document" "ai_summary" {
  statement {
    sid       = "ReadCosts"
    actions   = ["ce:GetCostAndUsage"]                 # no resource-level permissions
    resources = ["*"]
  }
  dynamic "statement" {                                # a profile ID: 1. the profile itself
    for_each = local.bedrock_is_profile ? [1] : []
    content {
      sid       = "InvokeThroughTheProfile"
      actions   = ["bedrock:InvokeModel"]              # the Converse API is authorized as InvokeModel
      resources = [local.bedrock_profile_arn]
    }
  }
  dynamic "statement" {                                # 2. the model behind it, ONLY through the profile
    for_each = local.bedrock_is_profile ? [1] : []
    content {
      sid       = "TheModelBehindTheProfile"
      actions   = ["bedrock:InvokeModel"]
      resources = ["arn:aws:bedrock:*::foundation-model/${local.bedrock_base_model}"] # * = the profile decides
      condition {
        test     = "StringEquals"
        variable = "bedrock:InferenceProfileArn"       # set by Bedrock when the call came through a profile
        values   = [local.bedrock_profile_arn]
      }
    }
  }
  dynamic "statement" {                                # a plain model ID: the model in our region
    for_each = local.bedrock_is_profile ? [] : [1]
    content {
      sid       = "InvokeOneModel"
      actions   = ["bedrock:InvokeModel"]
      resources = ["arn:aws:bedrock:${var.region}::foundation-model/${var.bedrock_model_id}"]
    }
  }
  statement {
    sid       = "SendSummary"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts[0].arn]
  }
}
```

`lambda/cost_summary.py` (the idea)

```python
costs, estimated, period = weekly_costs()       # Cost Explorer: 14 days by service (1 request = 0.01 USD)
cost_table = table(costs)                        # the REAL numbers
try:
    summary = summarize(cost_table, period)      # the model writes TEXT: "use ONLY the numbers in the table"
except Exception as error:
    summary = f"(The AI summary failed: {error})"   # the numbers are still worth a mail
body = f"{summary}\n\n{cost_table}\n\n..."
```

- **An inference profile** (`eu.…`) can send the request to any EU region where the model runs. The role needs
  `InvokeModel` on the **profile** and on the **model behind it**, in every region (`*`). Not `bedrock:*` on `*`.
- **The model only through the profile:** the `bedrock:InferenceProfileArn` condition lets the model be called only
  when the request came through our profile; a direct call of the model is refused. The second project's worker used
  this shape live; the summary got it after that project (the template's notes, "The second project").
- **`dynamic "statement"`:** a statement that exists only for a profile ID. `for_each = [1]` makes one, `[]` none:
  the policy has no empty or half-filled statement for a plain model ID.
- **The numbers from Cost Explorer, the text from the model:** a model could get numbers wrong unnoticed. In the live
  test the model failed (the account's Anthropic use case form was not submitted), and the mail still arrived with the
  real table: a model error costs only the text.
- **Three gates, only one is IAM** (md 18.4): the IAM permission, the model's availability **in this account** (a
  listed model answered "not available for this account"), and the one-time use case form.

### The script and the reminders

`scripts/cost-guardian.sh`: `plan`, `apply` (plan → `y/N` → apply; then confirm the mail), `test` (runs both functions
with `{"test": true}`: they send a mail even if all is well), `destroy` (type the project name). It refuses to run
if `project_name`, `owner` or `region` differ from the infra tfvars: it would watch another project.
`apply-all.sh` warns if the guardian is not installed; `teardown.sh` reminds that it still runs. Both only print.

## Permissions in this part

**AWS services working for you** (md 18): the newest kind of identity in the template.

| Identity                            | Trust                                           | May                                                                                                   |
| ----------------------------------- | ----------------------------------------------- | ----------------------------------------------------------------------------------------------------- |
| leftover function role              | `lambda.amazonaws.com`                          | `Describe*` (`*`), `eks:DescribeCluster` (our clusters), `sns:Publish` (our topic), its own log group |
| AI summary function role            | `lambda.amazonaws.com`                          | `ce:GetCostAndUsage`, `bedrock:InvokeModel` (one model), `sns:Publish`, its own log group             |
| two scheduler roles                 | `scheduler.amazonaws.com` + `aws:SourceAccount` | `lambda:InvokeFunction` on one function                                                               |
| AWS Budgets, Cost Anomaly Detection | –                                               | e-mail directly; no role, no topic policy                                                             |

- **Identity-based is enough for SNS:** the functions publish to a topic in the same account with `sns:Publish` on
  their roles. Budgets and anomaly detection would need a **resource-based** topic policy to publish to SNS, with its
  own confused deputy condition; their built-in e-mail avoids that.
- **The policy simulator does not see everything** (md 18.5): it said `allowed` for the cost allocation tags, the real
  call said `AccessDenied`. A real read call decides.

## Check it

```bash
./scripts/cost-guardian.sh plan
./scripts/cost-guardian.sh apply                     # then click the link in the mail
aws sns list-subscriptions-by-topic --topic-arn "$(terraform -chdir=terraform/account output -raw sns_topic_arn)"   # not PendingConfirmation
./scripts/cost-guardian.sh test                      # two mails
aws logs tail /aws/lambda/<project>-cost-guardian-leftovers --since 10m
aws scheduler list-schedules --query 'Schedules[].{name:Name,state:State}'

# before choosing cost_scope and the model
aws ce list-cost-allocation-tags --tag-keys Project  # AccessDenied → "region"
aws bedrock-runtime converse --model-id <id> --messages '[{"role":"user","content":[{"text":"OK?"}]}]'

# locally, without deploying (a venv with boto3; the mail is only printed)
PROJECT=my-project OWNER=my-name CLUSTER=my-project-eks MAX_HOURS=4 GRACE_MINUTES=60 \
  AWS_REGION=eu-west-1 DRY_RUN=1 ~/.venvs/aws/bin/python terraform/account/lambda/leftover_check.py
```

## When it fails

| Symptom                                                             | Meaning                                                                            |
| ------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| apply: "Linked account doesn't have access to cost allocation tags" | a member account: `cost_scope = "region"`                                          |
| apply with `"tag"`: "tag keys not found"                            | the tags have not appeared in the billing data yet: run an environment, wait a day |
| no mail from the functions                                          | the subscription is still `PendingConfirmation`                                    |
| the AI mail: "Model use case details have not been submitted"       | the account's one-time Anthropic use case form (Bedrock console)                   |
| "not available for this account" for a listed model                 | listed ≠ callable: choose a model a CLI call accepts                               |
| the forecast alert never comes                                      | not enough history yet (about five weeks)                                          |

## More

- `docs/notes.md`: "Phase 7: cost guardian".
- `docs/eks-jogosultsagok.md`: 16 (a shared account), 18 (service roles, the confused deputy, Bedrock, the simulator).
- **In the projects** (what the four applications did with it, what their live tests found):
  [cost](../the-projects-as-examples.md#cost).
