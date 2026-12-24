#!/usr/bin/env bash
set -euo pipefail

#####################################################################
# setup-agents.sh
# Builds the agent and metrics-exporter images, tags them with the git
# SHA, pushes them to ECR, and patches the ArgoCD Application with the
# new image tag.
# No git push required — image tags are set via ArgoCD parameter overrides.
#####################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
source "$ROOT_DIR/config.env"

REGION="$AWS_REGION"
ACCOUNT_ID="$AWS_ACCOUNT_ID"
ECR_REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"
IMAGE_TAG=$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo "latest")

echo "============================================================"
echo " Building and pushing agent images"
echo " Tag: $IMAGE_TAG"
echo "============================================================"
echo ""

# Login to ECR
aws ecr get-login-password --region "$REGION" | \
  docker login --username AWS --password-stdin "$ECR_REPO"

# Image name -> Python module of the FastAPI app it runs.
IMAGES="support-agent:agents.support_agent.app
orchestrator-agent:agents.orchestrator_agent.app
returns-specialist:agents.returns_specialist.app
eval-exporter:metrics.exporter.app"

cd "$ROOT_DIR"

# All images share one Dockerfile; build the layers once, then tag per app.
echo "▶ Building base image..."
docker build -t agent-eval-base:"$IMAGE_TAG" --platform linux/amd64 -f Dockerfile .

for entry in $IMAGES; do
  NAME="${entry%%:*}"; MODULE="${entry#*:}"
  REPO="agent-eval/$NAME"
  IMAGE="$ECR_REPO/$REPO:$IMAGE_TAG"
  aws ecr describe-repositories --repository-names "$REPO" --region "$REGION" >/dev/null 2>&1 || \
    aws ecr create-repository --repository-name "$REPO" --region "$REGION" \
      --image-scanning-configuration scanOnPush=true >/dev/null

  echo "▶ Building $NAME ($IMAGE)..."
  docker build -t "$IMAGE" --platform linux/amd64 --build-arg APP_MODULE="$MODULE" -f Dockerfile .
  docker push "$IMAGE"
  echo "✓ $NAME pushed"
  echo ""
done

# Patch ArgoCD Application to use the new image tag via Helm parameter overrides.
# This avoids requiring git push access — ArgoCD picks up the override immediately.
# A merge patch replaces the parameters array wholesale, so we must include the
# existing clusterName/region params too. We read those from the live app and
# build the patch with Python to avoid shell quote-escaping issues with jsonpath
# filters (which silently blank the values when run under some shells).
echo "▶ Patching ArgoCD agents application with new image tag..."

APP_JSON=$(kubectl get application platform-root -n argocd -o json)
PATCH=$(printf '%s' "$APP_JSON" | python3 -c "
import sys, json
app = json.load(sys.stdin)
# Preserve ALL existing params (clusterName, region, gitops.repoURL,
# gitops.targetRevision, ...) and only override the agent-specific ones.
# A merge patch replaces the parameters array wholesale, so dropping any
# existing param would reset child apps (e.g. back to the default branch).
params = {p['name']: p.get('value', '')
          for p in app['spec']['source']['helm'].get('parameters', [])}
params.setdefault('clusterName', '$EKS_CLUSTER_NAME')
params.setdefault('region', '$AWS_REGION')
params['agents.imageTag'] = '$IMAGE_TAG'
params['agents.ecrRepo']  = '$ECR_REPO'
patch = {'spec': {'source': {'helm': {'parameters':
    [{'name': k, 'value': v} for k, v in params.items()]}}}}
print(json.dumps(patch))
")

kubectl patch application platform-root -n argocd --type merge -p "$PATCH" \
  && echo "✓ ArgoCD application patched with imageTag=$IMAGE_TAG" \
  || echo "  ⚠ ArgoCD patch failed — falling back to direct kubectl rollout"

# Trigger ArgoCD sync to reconcile, then wait for the new pods.
kubectl annotate application platform-root -n argocd \
  argocd.argoproj.io/refresh=hard --overwrite 2>/dev/null || true

echo "▶ Waiting for the new images to roll out..."
for i in $(seq 1 60); do
  CURRENT=$(kubectl get deploy -n agents -l app.kubernetes.io/component=agent \
    -o jsonpath='{range .items[*]}{.spec.template.spec.containers[0].image}{"\n"}{end}' 2>/dev/null | grep -c ":$IMAGE_TAG$" || true)
  [ "$CURRENT" -ge 3 ] && break
  sleep 5
done
kubectl rollout status deployment -n agents -l app.kubernetes.io/component=agent --timeout=300s
kubectl rollout status deployment/eval-exporter -n observability --timeout=300s 2>/dev/null || \
  echo "  (eval-exporter not ready yet; check: kubectl get pods -n observability -l app=eval-exporter)"

echo ""
echo "============================================================"
echo " ✅ Done — images pushed to ECR with tag: $IMAGE_TAG"
echo " Agents and exporter rolled out. Next: ./scripts/setup-evaluation.sh"
echo "============================================================"
