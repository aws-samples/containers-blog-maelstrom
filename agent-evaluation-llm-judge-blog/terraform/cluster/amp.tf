# ---------------------------------------------------------------
# Amazon Managed Service for Prometheus (AMP) for evaluation metrics.
#
#   eval-exporter (/metrics) -> OTel Collector (scrape + SigV4 remote write) -> AMP
#   Grafana (SigV4 query, Pod Identity) -> AMP
#
# Both in-cluster components get AWS credentials through EKS Pod Identity,
# scoped to this one workspace.
# ---------------------------------------------------------------
resource "aws_prometheus_workspace" "eval" {
  alias = "${var.cluster_name}-agent-eval"
  tags  = var.tags
}

data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

# OTel Collector: remote write only.
resource "aws_iam_role" "amp_writer" {
  name               = "${var.cluster_name}-amp-writer"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "amp_writer" {
  name = "amp-remote-write"
  role = aws_iam_role.amp_writer.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["aps:RemoteWrite"]
      Resource = aws_prometheus_workspace.eval.arn
    }]
  })
}

resource "aws_eks_pod_identity_association" "otel_collector" {
  cluster_name    = module.eks.cluster_name
  namespace       = "observability"
  service_account = "otel-collector-opentelemetry-collector"
  role_arn        = aws_iam_role.amp_writer.arn
}

# Grafana: read-only queries.
resource "aws_iam_role" "amp_reader" {
  name               = "${var.cluster_name}-amp-reader"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "amp_reader" {
  name = "amp-query"
  role = aws_iam_role.amp_reader.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["aps:QueryMetrics", "aps:GetSeries", "aps:GetLabels", "aps:GetMetricMetadata"]
      Resource = aws_prometheus_workspace.eval.arn
    }]
  })
}

resource "aws_eks_pod_identity_association" "grafana" {
  cluster_name    = module.eks.cluster_name
  namespace       = "observability"
  service_account = "grafana"
  role_arn        = aws_iam_role.amp_reader.arn
}
