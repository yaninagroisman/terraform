# Kubernetes logging, part 1: EKS -> Fluent Bit -> CloudWatch Logs
#
# Fluent Bit runs as a DaemonSet (one pod per node), tails only the container log files of the
# weather-app pods on that node and ships them to one CloudWatch log group with 7-day retention.
# New pods (rolling updates, rescheduling) are picked up automatically: the tail input re-scans
# its path pattern every refreshInterval seconds.
#
# AWS permissions come from EKS Pod Identity (the eks-pod-identity-agent add-on is already in
# modules/eks): an IAM role trusted by pods.eks.amazonaws.com, associated with the fluent-bit
# ServiceAccount. Fluent Bit may only write to this one log group; it cannot create groups.

locals {
  logging_namespace       = "logging"
  fluent_bit_sa           = "fluent-bit"
  weather_app_log_group   = "/aws/eks/${local.cluster_name}/weather-app"
  fluent_bit_chart_ver    = "0.2.0" # aws/eks-charts aws-for-fluent-bit
  fluent_bit_image_tag    = "3.2.1" # public.ecr.aws/aws-observability/aws-for-fluent-bit
  weather_app_log_pattern = "/var/log/containers/weather-app-*_weather_*.log"
}

# ---------- Log group (created by Terraform, so retention and deletion are under our control) ----------

resource "aws_cloudwatch_log_group" "weather_app" {
  name              = local.weather_app_log_group
  retention_in_days = var.logs_retention_days

  tags = {
    Project = var.project_name
    App     = "weather-app"
  }
}

# ---------- IAM role for Fluent Bit (EKS Pod Identity, least privilege) ----------

data "aws_iam_policy_document" "fluent_bit_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "fluent_bit" {
  name               = "${var.project_name}-fluent-bit"
  assume_role_policy = data.aws_iam_policy_document.fluent_bit_assume.json
}

data "aws_iam_policy_document" "fluent_bit" {
  statement {
    sid = "WriteWeatherAppLogs"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "logs:DescribeLogStreams",
    ]
    resources = [
      aws_cloudwatch_log_group.weather_app.arn,
      "${aws_cloudwatch_log_group.weather_app.arn}:log-stream:*",
    ]
  }
}

resource "aws_iam_role_policy" "fluent_bit" {
  name   = "write-weather-app-logs"
  role   = aws_iam_role.fluent_bit.id
  policy = data.aws_iam_policy_document.fluent_bit.json
}

# Pods using this ServiceAccount get the role's temporary credentials from the Pod Identity Agent.
# The association must exist BEFORE the DaemonSet pods start (credentials are injected at pod creation).
resource "aws_eks_pod_identity_association" "fluent_bit" {
  cluster_name    = module.eks.cluster_name
  namespace       = local.logging_namespace
  service_account = local.fluent_bit_sa
  role_arn        = aws_iam_role.fluent_bit.arn
}

# ---------- Fluent Bit DaemonSet ----------

resource "helm_release" "fluent_bit" {
  name             = "fluent-bit"
  namespace        = local.logging_namespace
  create_namespace = true
  repository       = "https://aws.github.io/eks-charts"
  chart            = "aws-for-fluent-bit"
  version          = local.fluent_bit_chart_ver
  wait             = true
  timeout          = 300

  values = [yamlencode({
    image = {
      repository = "public.ecr.aws/aws-observability/aws-for-fluent-bit"
      tag        = local.fluent_bit_image_tag
    }

    serviceAccount = {
      create = true
      name   = local.fluent_bit_sa
    }

    # Only the weather-app containers: <pod>_<namespace>_<container>-<id>.log
    input = {
      enabled         = true
      tag             = "kube.*"
      path            = local.weather_app_log_pattern
      db              = "/var/log/flb_weather_app.db" # read offsets survive pod restarts (hostPath)
      multilineParser = "docker, cri"
      memBufLimit     = "5MB"
      skipLongLines   = "On"
      refreshInterval = 10 # seconds; how fast new pods are discovered
    }

    # Adds pod_name, namespace_name, container_name and labels to every record.
    filter = {
      enabled           = true
      match             = "kube.*"
      mergeLog          = "Off" # the app logs plain text, nothing to merge
      keepLog           = "On"
      k8sLoggingParser  = "Off"
      k8sLoggingExclude = "Off"
      bufferSize        = "64k"
      extraFilters      = <<-EOT
        Labels              On
        Annotations         Off
      EOT
    }

    cloudWatchLogs = {
      enabled           = true
      match             = "kube.*"
      region            = var.aws_region
      logGroupName      = aws_cloudwatch_log_group.weather_app.name
      logStreamPrefix   = "weather-app."                                          # fallback name
      logStreamTemplate = "$kubernetes['namespace_name'].$kubernetes['pod_name']" # one stream per pod
      autoCreateGroup   = false                                                   # Terraform owns the group
      extraOutputs      = <<-EOT
        Retry_Limit         10
      EOT
    }

    resources = {
      requests = { cpu = "25m", memory = "50Mi" }
      limits   = { memory = "200Mi" }
    }

    # Run on every node, also nodes that get tainted later (e.g. a CI node group)
    tolerations = [{ operator = "Exists" }]
  })]

  depends_on = [
    aws_eks_pod_identity_association.fluent_bit,
    aws_iam_role_policy.fluent_bit,
    helm_release.aws_load_balancer_controller, # its webhook mutates pods/services cluster-wide
  ]
}
