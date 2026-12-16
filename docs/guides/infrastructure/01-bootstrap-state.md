# 01. Bootstrap: the state bucket and the S3 backend

## The problem

Terraform remembers what it created in a **state** file. On one laptop a local file works; for CI, for a second
machine, or for a teardown script, the state must live somewhere shared, safe and locked: an S3 bucket. But the bucket
itself must exist before any root can keep its state in it, and a root cannot keep its state in a bucket it is about to
create. Hence a tiny first root, `bootstrap`, with a local state of its own.

The state can contain secrets in plain text (a generated password, every attribute of every resource), so the bucket
is the most protected thing in the account.

## The pieces

| Piece                       | Where                                                           | Role                                                        |
| --------------------------- | --------------------------------------------------------------- | ----------------------------------------------------------- |
| the bucket and its settings | `terraform/bootstrap/main.tf`                                   | versioned, encrypted, private, HTTPS only, undeletable      |
| the bootstrap's own state   | `terraform/bootstrap/terraform.tfstate`                         | local, git-ignored: lose it and the bucket must be imported |
| the backend block           | `terraform/infra/versions.tf`, `terraform/platform/versions.tf` | `key`, locking, encryption (the same everywhere)            |
| the bucket name and region  | `backend.hcl` (generated, git-ignored)                          | given at `init`                                             |
| the local override          | `backend_override.tf` (from the committed `.example`)           | plans without a bucket                                      |
| the teardown override       | `terraform/bootstrap/zz_teardown_override.tf` (temporary)       | lets `teardown.sh` delete the bucket                        |

## The picture

```mermaid
flowchart LR
    subgraph B["s3://PROJECT-tfstate-ACCOUNT-REGION"]
        I["infra/terraform.tfstate"]
        IL["infra/terraform.tfstate.tflock<br/>(only while a plan/apply runs)"]
        P["platform/terraform.tfstate"]
    end
    BOOT["bootstrap<br/>(local state)"] -- creates --> B
    TI["terraform -chdir=infra plan"] -- "key = infra/…" --> I
    TI -. "lock" .-> IL
    TP["terraform -chdir=platform plan"] -- "key = platform/…" --> P
```

One bucket, one file per root (its `key`), and a `.tflock` object next to a file while someone works on it.

## The code

### The name: globally unique

`terraform/bootstrap/main.tf`

```hcl
data "aws_caller_identity" "current" {}

locals {
  bucket_name = "${var.project_name}-tfstate-${data.aws_caller_identity.current.account_id}-${var.region}"
}
```

- S3 bucket names are global across **every AWS account in the world**: the account ID makes ours unique, the region
  keeps two regions of the same project apart.
- `data "aws_caller_identity"` asks AWS "who am I?". Safe here, because the account ID is the same whoever runs it. It
  would **not** be safe for an admin list: then whoever runs Terraform would become the admin (md 7.6).
- The `project_name` validation (3–20 characters, lowercase) keeps the full name under the 63-character S3 limit:

`terraform/bootstrap/variables.tf`

```hcl
validation {
  condition     = can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", var.project_name))
  error_message = "project_name must be 3-20 chars: lowercase letters, digits and hyphens, starting with a letter."
}
```

### The bucket and its protections

```hcl
resource "aws_s3_bucket" "tfstate" {
  bucket = local.bucket_name
  lifecycle {
    prevent_destroy = true               # a `terraform destroy` stops with an error instead of deleting it
  }
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration { status = "Enabled" }   # every state write = a new version: a broken state can be restored
}

resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }   # S3-managed keys: free (KMS costs)
  }
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true         # all four: it can never become public, not even by a mistake later
}

resource "aws_s3_bucket_lifecycle_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"
    filter {}                            # every object
    noncurrent_version_expiration { noncurrent_days = 90 }
  }
}
```

- **Since AWS provider v4 every bucket setting is a separate resource**, linked with `bucket = …id`. Old examples
  still have them as blocks inside `aws_s3_bucket`: they do not work any more.
- Versioning without a lifecycle rule would keep every version forever: the bucket would only grow.

### The bucket policy: a resource-based Deny

```hcl
data "aws_iam_policy_document" "tfstate" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    principals {
      type        = "*"
      identifiers = ["*"]                 # everyone: this is a Deny, so "everyone" is what we want
    }
    resources = [
      aws_s3_bucket.tfstate.arn,          # the bucket itself (ListBucket, …)
      "${aws_s3_bucket.tfstate.arn}/*",   # the objects in it (GetObject on the state file)
    ]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  policy = data.aws_iam_policy_document.tfstate.json
}
```

- **Resource-based** (md 4.3): it lives on the bucket and says who may do what _with this bucket_, so it has a
  `principals` block. An identity-based policy (on a role) has none: there the principal is whoever it is attached to.
- **Two resource ARNs** (md 4.2): without `/*` the objects are not covered, and reading the state file over HTTP would
  not be denied.
- **An explicit Deny always wins** (md 4.4): not even an administrator can read the state over HTTP.
- It does not clash with `block_public_policy`: that blocks policies that _allow_ public access; a Deny makes nothing public.
- The policy document uses the bucket ARN, which is `known after apply`: the plan says "will be read during apply".
  That is a data source being computed late, not an extra resource.

### The backend of the other roots

`terraform/infra/versions.tf` (platform: the same with `key = "platform/terraform.tfstate"`)

```hcl
terraform {
  backend "s3" {
    key          = "infra/terraform.tfstate"  # the path of this root's state INSIDE the bucket
    use_lockfile = true                       # native S3 locking: a .tflock object, no DynamoDB table
    encrypt      = true
  }
}
```

`backend.hcl` (generated by `apply-all.sh` from the bootstrap output, git-ignored)

```hcl
bucket = "<project>-tfstate-<account_id>-<region>"
region = "eu-west-1"
```

- **Partial configuration:** no variables are allowed in a `backend` block (Terraform reads it before anything else).
  And a hard-coded bucket name would put the account ID into a public repository. So the block has what is the same
  everywhere, and `terraform init -backend-config=backend.hcl` gives the rest (CI: `-backend-config="bucket=…"` flags).
- **`use_lockfile`** (Terraform 1.10+): while a plan or apply runs, a `.tflock` object sits next to the state; a second
  run waits (`-lock-timeout=5m`) or fails. Even a `plan` writes it, which is why the read-only CI role may write
  `*.tflock` and nothing else in the bucket (guide 05).
- The `key` is a path inside the bucket, not a folder of the repo: moving the roots in the repo never changed it.

### Working without a bucket: the local override

`terraform/infra/backend_override.tf.example` (copied to `backend_override.tf`, git-ignored)

```hcl
terraform {
  backend "local" {}
}
```

- Files ending in `_override.tf` are loaded **last**, and their blocks **replace** the blocks with the same name. Here
  the `backend "s3"` becomes `backend "local"`, on this machine only.
- With it you can `plan` before the first apply and after a teardown. **Never apply** in this mode: the real state is
  in S3, a local apply would create everything a second time next to it.
- `apply-all.sh` deletes the override after the bootstrap; `teardown.sh` copies it back at the end. After that,
  `terraform init -reconfigure` before a local plan ("Backend type changed from s3 to local").
- `apply-all.sh` stops if a local `terraform.tfstate` has resources in it: something was applied in local mode, and
  deleting the override would orphan those resources.

### Deleting the bucket at the end: an override again

`prevent_destroy` cannot take a variable, and the code must not be edited for a teardown. Override files can change
lifecycle arguments, so `teardown.sh` writes a temporary one:

`terraform/bootstrap/zz_teardown_override.tf` (written and removed by `teardown.sh`)

```hcl
resource "aws_s3_bucket" "tfstate" {
  force_destroy = true             # Terraform empties the bucket, every object VERSION included
  lifecycle {
    prevent_destroy = false
  }
}
```

Then `apply -target=aws_s3_bucket.tfstate` (writes `force_destroy` into the state), `destroy`, and the file is removed;
a `trap` removes it even if a step fails. Everything goes through Terraform, no manual `aws s3 rm`.

## Permissions in this part

| Who                   | Needs                                                        | Where it comes from                            |
| --------------------- | ------------------------------------------------------------ | ---------------------------------------------- |
| you (local)           | create the bucket and its settings; read and write the state | your IAM user / role                           |
| CI plan role          | read the state; write only `*.tflock`                        | `ReadOnlyAccess` + an inline policy (guide 05) |
| CI apply role         | read and write the state                                     | `AdministratorAccess` (guide 05)               |
| **anyone, over HTTP** | **nothing**                                                  | the bucket policy's explicit Deny              |
| the public            | nothing                                                      | public access block                            |

The bucket policy is the only **resource-based** policy here; everything else is identity-based. Within one account
either side may grant access (md 4.4); the Deny on the resource side overrides both.

## Check it

```bash
B=$(terraform -chdir=terraform/bootstrap output -raw state_bucket_name)
aws s3api get-bucket-versioning --bucket "$B"                    # "Status": "Enabled"
aws s3api get-public-access-block --bucket "$B"                  # all four true
aws s3api get-bucket-policy --bucket "$B" --query Policy --output text | jq '.Statement[].Sid'   # "DenyInsecureTransport"
aws s3 ls "s3://$B/" --recursive                                 # infra/…, platform/… (and a .tflock during a run)
ls terraform/infra/backend_override.tf 2>/dev/null && echo "local mode" || echo "S3 mode"
```

## When it fails

| Symptom                                                           | Meaning and fix                                                                                         |
| ----------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------- |
| `BucketAlreadyExists`                                             | the name is taken in another account: another `project_name`                                            |
| `Error acquiring the state lock` (`.tflock`)                      | another run holds it (CI?): wait; a crashed run: `terraform force-unlock <id>` only if sure nobody runs |
| `Backend configuration changed` / `type changed from s3 to local` | the override came back (teardown): `terraform init -reconfigure`                                        |
| `Instance cannot be destroyed` (`prevent_destroy`)                | working as designed: only `teardown.sh` removes the bucket                                              |
| the bootstrap's local state is lost                               | the bucket still exists: `terraform import aws_s3_bucket.tfstate <name>` (and its settings)             |

## More

- `docs/notes.md`: "Phase 0" (the bootstrap root), "Phase 1" (the S3 backend), "Lifecycle scripts" (the override lifecycle, the state bucket at teardown).
- `docs/eks-jogosultsagok.md`: 4.2 (two resource ARNs), 4.3 (resource-based policies), 4.4 (explicit Deny), 4.5 (conditions).
