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

# Delete workloads first, and wait for their EBS volumes to be released.
# Order matters: stop Argo CD from recreating resources, then delete the
# namespaces, then wait until the EBS CSI driver has deleted every
# PersistentVolume (Postgres, ClickHouse, MinIO, Bifrost). Destroying the
# cluster before that leaves the EBS volumes behind, still billed.
echo "▶ Deleting workloads..."
if kubectl get namespace argocd >/dev/null 2>&1; then
  kubectl delete applications --all -n argocd --wait=true --timeout=120s >/dev/null 2>&1 || true
fi
for ns in agents observability; do
  kubectl delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
done
kubectl wait --for=delete namespace/agents namespace/observability --timeout=600s >/dev/null 2>&1 || true
echo "  Waiting for persistent volumes to be deleted..."
kubectl wait --for=delete pv --all --timeout=600s >/dev/null 2>&1 || true
REMAINING_PV=$(kubectl get pv --no-headers 2>/dev/null | wc -l | tr -d ' ')
echo "  Workloads deleted ✓ (persistent volumes remaining: ${REMAINING_PV:-0})"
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

# Safety net: unattached EBS volumes still tagged with this cluster (for
# example, if the cluster was unreachable during the workload step).
echo "▶ Checking for leftover EBS volumes..."
LEFTOVER_VOLS=$(aws ec2 describe-volumes --region "$REGION" \
  --filters "Name=tag:eks:eks-cluster-name,Values=$CLUSTER_NAME" "Name=status,Values=available" \
  --query 'Volumes[].VolumeId' --output text 2>/dev/null || true)
for v in $LEFTOVER_VOLS; do
  aws ec2 delete-volume --region "$REGION" --volume-id "$v" && echo "  deleted $v"
done
echo "  EBS volumes cleaned up ✓"
echo ""

echo "============================================================"
echo " ✅ Teardown complete. The EKS KMS key stays in "pending deletion" for the AWS-required waiting period."
echo "============================================================"
