# Kubernetes logging, part 2: CloudWatch Logs -> Lambda -> Make webhook -> Discord
#
#   log group (all weather-app lines)
#     └─ subscription filter: only lines whose "log" field contains ERROR, WARNING or CRITICAL
#          └─ Lambda log-forwarder (async invoke: 2 retries, then on-failure -> DLQ)
#               ├─ reads the Make webhook URL from Secrets Manager (value never in Terraform)
#               ├─ POSTs {application, namespace, pod, raw_log} per line, retries 429/5xx
#               └─ lines it still cannot deliver -> SQS DLQ (replayable)
#
# Alarms (SNS, optional email): Lambda errors, messages in the DLQ, and "no logs arrive at all"
# (Fluent Bit or the app is down) — the pipeline monitors itself.

locals {
  log_forwarder_name = "${var.project_name}-log-forwarder"

  # JSON filter pattern on the Fluent Bit record: match the application line only, not metadata.
  # CRITICAL is included because gunicorn logs worker timeouts as [CRITICAL].
  error_warning_filter = "{ ($.log = \"*ERROR*\") || ($.log = \"*WARNING*\") || ($.log = \"*CRITICAL*\") }"

  # "-*" = random suffix that Secrets Manager adds to every secret ARN
  make_webhook_secret_arn = "arn:aws:secretsmanager:${var.aws_region}:${data.aws_caller_identity.current.account_id}:secret:${var.make_webhook_secret_name}-*"
}

# ---------- Lambda package (built from lambda/log_forwarder on every plan) ----------

data "archive_file" "log_forwarder" {
  type        = "zip"
  source_dir  = "${path.module}/lambda/log_forwarder"
  output_path = "${path.module}/.build/log-forwarder.zip"
  excludes    = ["__pycache__"]
}

# ---------- Dead-letter queue ----------

resource "aws_sqs_queue" "log_forwarder_dlq" {
  name                       = "${local.log_forwarder_name}-dlq"
  message_retention_seconds  = 1209600 # 14 days, the SQS maximum
  visibility_timeout_seconds = 120     # > Lambda timeout, needed for the replay event source
  sqs_managed_sse_enabled    = true
}

# ---------- IAM role for the Lambda ----------

data "aws_iam_policy_document" "log_forwarder_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "log_forwarder" {
  name               = local.log_forwarder_name
  assume_role_policy = data.aws_iam_policy_document.log_forwarder_assume.json
}

data "aws_iam_policy_document" "log_forwarder" {
  statement {
    sid       = "OwnLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.log_forwarder.arn}:*"]
  }
  statement {
    sid       = "ReadMakeWebhookUrl"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [local.make_webhook_secret_arn]
  }
  statement {
    sid = "DeadLetterQueue" # send undelivered lines; receive/delete only used during replay
    actions = [
      "sqs:SendMessage",
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:GetQueueAttributes",
    ]
    resources = [aws_sqs_queue.log_forwarder_dlq.arn]
  }
}

resource "aws_iam_role_policy" "log_forwarder" {
  name   = "log-forwarder"
  role   = aws_iam_role.log_forwarder.id
  policy = data.aws_iam_policy_document.log_forwarder.json
}

# ---------- Lambda ----------

# Created before the function, so Lambda does not create its own log group with infinite retention
resource "aws_cloudwatch_log_group" "log_forwarder" {
  name              = "/aws/lambda/${local.log_forwarder_name}"
  retention_in_days = var.logs_retention_days
}

resource "aws_lambda_function" "log_forwarder" {
  function_name    = local.log_forwarder_name
  description      = "Forwards weather-app WARNING/ERROR logs from CloudWatch to the Make webhook"
  role             = aws_iam_role.log_forwarder.arn
  runtime          = "python3.13"
  architectures    = ["arm64"] # Graviton: ~20% cheaper per GB-second
  handler          = "handler.lambda_handler"
  filename         = data.archive_file.log_forwarder.output_path
  source_code_hash = data.archive_file.log_forwarder.output_base64sha256
  memory_size      = 128
  timeout          = 60

  # null = no reservation. 1 = strictly one batch at a time (gentlest on Discord rate limits), but
  # only possible if the account concurrency limit leaves 10 unreserved (new accounts have 10 total).
  reserved_concurrent_executions = var.log_forwarder_reserved_concurrency

  environment {
    variables = {
      WEBHOOK_SECRET_ID         = var.make_webhook_secret_name # the NAME, not the value
      DLQ_URL                   = aws_sqs_queue.log_forwarder_dlq.url
      MAX_EVENTS_PER_INVOCATION = "10"
      POST_DELAY_SECONDS        = "0.5"
      LOG_LEVEL                 = "INFO"
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.log_forwarder.name
  }

  depends_on = [aws_iam_role_policy.log_forwarder]
}

# CloudWatch Logs invokes the function asynchronously: Lambda queues the event, retries twice on
# error and then hands the whole event to the DLQ (on-failure destination) for replay.
resource "aws_lambda_function_event_invoke_config" "log_forwarder" {
  function_name                = aws_lambda_function.log_forwarder.function_name
  maximum_retry_attempts       = 2
  maximum_event_age_in_seconds = 3600

  destination_config {
    on_failure {
      destination = aws_sqs_queue.log_forwarder_dlq.arn
    }
  }
}

# DLQ replay: OFF by default. Set log_forwarder_replay_enabled = true and apply to re-send what is
# in the DLQ (after fixing the cause), then set it back to false.
resource "aws_lambda_event_source_mapping" "log_forwarder_replay" {
  event_source_arn        = aws_sqs_queue.log_forwarder_dlq.arn
  function_name           = aws_lambda_function.log_forwarder.arn
  enabled                 = var.log_forwarder_replay_enabled
  batch_size              = 5
  function_response_types = ["ReportBatchItemFailures"]
}

# ---------- Subscription filter: only ERROR / WARNING reach the Lambda ----------

resource "aws_lambda_permission" "log_forwarder_from_logs" {
  statement_id   = "AllowCloudWatchLogsInvoke"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.log_forwarder.function_name
  principal      = "logs.amazonaws.com"
  source_arn     = "${aws_cloudwatch_log_group.weather_app.arn}:*"
  source_account = data.aws_caller_identity.current.account_id
}

resource "aws_cloudwatch_log_subscription_filter" "weather_app_errors" {
  name            = "weather-app-error-warning-to-lambda"
  log_group_name  = aws_cloudwatch_log_group.weather_app.name
  filter_pattern  = local.error_warning_filter
  destination_arn = aws_lambda_function.log_forwarder.arn

  depends_on = [aws_lambda_permission.log_forwarder_from_logs]
}

# ---------- Monitoring of the pipeline itself ----------

resource "aws_sns_topic" "logging_alerts" {
  name = "${var.project_name}-logging-alerts"
}

resource "aws_sns_topic_subscription" "logging_alerts_email" {
  count     = var.logging_alert_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.logging_alerts.arn
  protocol  = "email"
  endpoint  = var.logging_alert_email # AWS sends a confirmation email first
}

resource "aws_cloudwatch_metric_alarm" "log_forwarder_errors" {
  alarm_name          = "${local.log_forwarder_name}-errors"
  alarm_description   = "The log forwarder Lambda failed (Make unreachable, secret missing, bug)"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.log_forwarder.function_name }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.logging_alerts.arn]
  ok_actions          = [aws_sns_topic.logging_alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "log_forwarder_dlq" {
  alarm_name          = "${local.log_forwarder_name}-dlq-not-empty"
  alarm_description   = "Some WARNING/ERROR lines were not delivered to Make and wait in the DLQ"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.log_forwarder_dlq.name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.logging_alerts.arn]
  ok_actions          = [aws_sns_topic.logging_alerts.arn]
}

# The ALB health checks make the app log a line every few seconds, so silence means Fluent Bit
# (or the app) is not working. treat_missing_data = breaching: no datapoints = no logs = alarm.
resource "aws_cloudwatch_metric_alarm" "weather_app_no_logs" {
  alarm_name          = "${var.project_name}-weather-app-no-logs"
  alarm_description   = "No weather-app log events reached CloudWatch for 15 minutes"
  namespace           = "AWS/Logs"
  metric_name         = "IncomingLogEvents"
  dimensions          = { LogGroupName = aws_cloudwatch_log_group.weather_app.name }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 3
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  alarm_actions       = [aws_sns_topic.logging_alerts.arn]
  ok_actions          = [aws_sns_topic.logging_alerts.arn]
}
