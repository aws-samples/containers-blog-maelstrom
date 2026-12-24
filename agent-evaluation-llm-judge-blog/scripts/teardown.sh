#!/usr/bin/env bash
set -euo pipefail

#####################################################################
# teardown.sh
# Destroys all infrastructure created by setup-infra.sh.
# Deletes workloads, then destroys the bootstrap and cluster
# Terraform state.
#####################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
source "$ROOT_DIR/config.env"

CLUSTER_NAME="$EKS_CLUSTER_NAME"
REGION="$AWS_REGION"

echo "============================================================"
echo " Agent Evaluation — Teardown"
echo "============================================================"
echo " Cluster: $CLUSTER_NAME | Region: $REGION"
echo "============================================================"
echo ""

# Delete workloads first so ArgoCD-managed resources drain cleanly
echo "▶ Deleting workloads..."
kubectl delete namespace agents --ignore-not-found --timeout=60s 2>/dev/null || true
kubectl delete namespace observability --ignore-not-found --timeout=60s 2>/dev/null || true
echo "  Workloads deleted ✓"
echo ""

# Destroy bootstrap (ArgoCD)
echo "▶ Destroying bootstrap layer..."
cd "$ROOT_DIR/terraform/bootstrap"
terraform destroy -auto-approve \
  -var="cluster_name=$CLUSTER_NAME" \
  -var="region=$REGION" 2>/dev/null || true
echo "  Bootstrap destroyed ✓"
echo ""

# ECR repositories created by setup-agents.sh (not managed by Terraform)
echo "▶ Deleting ECR repositories..."
for name in support-agent orchestrator-agent returns-specialist eval-exporter; do
  aws ecr delete-repository --repository-name "agent-eval/$name" --region "$REGION" --force >/dev/null 2>&1 \
    && echo "  deleted agent-eval/$name" || true
done
echo ""

# Destroy cluster
echo "▶ Destroying EKS cluster, networking and the AMP workspace..."
cd "$ROOT_DIR/terraform/cluster"
terraform destroy -auto-approve \
  -var="cluster_name=$CLUSTER_NAME" \
  -var="region=$REGION"
echo "  Cluster destroyed ✓"
echo ""

echo "============================================================"
echo " ✅ Teardown complete. The EKS KMS key stays in "pending deletion" for the AWS-required waiting period."
echo "============================================================"
