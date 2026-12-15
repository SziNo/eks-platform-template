# ==========================================================================================
# A Python function that runs on a schedule: the function, its own role (md 4.2: a role per identity),
# its log group, and an EventBridge Scheduler schedule with the role the scheduler uses to start it.
# Two identities, two roles: the FUNCTION's role (what it may do in AWS) and the SCHEDULER's role
# (it may only start this one function).
# ==========================================================================================

data "aws_caller_identity" "current" {}

# ---------- The code: one .py file zipped (no dependencies: boto3 is in the Lambda runtime) ----------
data "archive_file" "code" {
  type        = "zip"
  source_file = var.source_file
  output_path = "${path.module}/.build/${var.name}.zip" # git-ignored, made again by every plan
}

# ---------- The log group: created by us, so it has a retention and goes away with destroy ----------
resource "aws_cloudwatch_log_group" "this" {
  name              = "/aws/lambda/${var.name}" # the name Lambda writes to
  retention_in_days = 14
}

# ---------- The function's role ----------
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

# Inline (md 4.3): it belongs to this one role, nothing else uses it
resource "aws_iam_role_policy" "function" {
  name   = "permissions"
  role   = aws_iam_role.function.id
  policy = var.policy_json
}

data "aws_iam_policy_document" "logs" {
  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.this.arn}:*"] # only its own log group
  }
}

resource "aws_iam_role_policy" "logs" {
  name   = "logs"
  role   = aws_iam_role.function.id
  policy = data.aws_iam_policy_document.logs.json
}

# ---------- The function ----------
resource "aws_lambda_function" "this" {
  function_name    = var.name
  description      = var.description
  role             = aws_iam_role.function.arn
  runtime          = "python3.13"
  architectures    = ["arm64"] # Graviton: cheaper per second than x86 for the same small job
  handler          = var.handler
  filename         = data.archive_file.code.output_path
  source_code_hash = data.archive_file.code.output_base64sha256 # a code change means a new version
  memory_size      = 256
  timeout          = var.timeout

  environment {
    variables = var.environment
  }

  # The log group and the rights must exist before the first run
  depends_on = [aws_cloudwatch_log_group.this, aws_iam_role_policy.logs]
}

# ---------- The schedule and the scheduler's role ----------
data "aws_iam_policy_document" "scheduler_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    # Only schedules of THIS account may use the role (the "confused deputy" protection)
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "scheduler" {
  name               = "${var.name}-scheduler"
  assume_role_policy = data.aws_iam_policy_document.scheduler_trust.json
}

data "aws_iam_policy_document" "invoke" {
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.this.arn] # this one function, nothing else
  }
}

resource "aws_iam_role_policy" "scheduler" {
  name   = "invoke"
  role   = aws_iam_role.scheduler.id
  policy = data.aws_iam_policy_document.invoke.json
}

resource "aws_scheduler_schedule" "this" {
  name                = var.name
  schedule_expression = var.schedule_expression

  flexible_time_window {
    mode = "OFF" # exactly on time
  }

  target {
    arn      = aws_lambda_function.this.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({ source = "schedule" }) # the event the function gets (a test run sends {"test": true})
  }
}
