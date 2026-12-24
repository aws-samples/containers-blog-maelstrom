#!/usr/bin/env bash
set -euo pipefail

#####################################################################
# setup-infra.sh
# Provisions infrastructure and bootstraps ArgoCD which then manages
# all workloads (agents, Bifrost, Langfuse, OTel Collector, metrics
# exporter, Grafana) via GitOps.
#
# What this script does:
#   1. Terraform: VPC, EKS cluster (Auto Mode), Pod Identity, AMP workspace
#   2. Configures kubectl
#   3. Bootstraps ArgoCD
#   4. Generates credentials (no secrets committed to git)
#   5. Syncs the ArgoCD root Application (which deploys everything else)
#
# EKS Auto Mode handles compute — no node groups or managed node pools.
# Pods run on Auto Mode managed instances that scale automatically.
#
# Prerequisites:
#   - AWS CLI v2 configured with credentials
#   - Terraform >= 1.5
#   - kubectl
#
# Safe to re-run: existing credentials are kept (regenerating them would lock
# Langfuse out of its own Postgres/ClickHouse data).
#####################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
source "$ROOT_DIR/config.env"

CLUSTER_NAME="$EKS_CLUSTER_NAME"
REGION="$AWS_REGION"

echo "============================================================"
echo " Agent Evaluation (LLM-as-a-judge) — Infrastructure Setup"
echo "============================================================"
echo " Cluster:  $CLUSTER_NAME"
echo " Region:   $REGION"
echo "============================================================"
echo ""

# ---------------------------------------------------------------
# Step 1: Provision EKS cluster + networking + IAM
# ---------------------------------------------------------------
echo "▶ [1/5] Provisioning EKS cluster and AWS resources..."
echo "         (EKS Auto Mode, Pod Identity, Amazon Managed Service for Prometheus)"
echo ""

cd "$ROOT_DIR/terraform/cluster"

terraform init -input=false

terraform plan \
  -var="cluster_name=$CLUSTER_NAME" \
  -var="region=$REGION" \
  -out=tfplan

terraform apply -auto-approve tfplan

export EKS_CLUSTER_NAME=$(terraform output -raw cluster_name)
EKS_VERSION=$(terraform output -raw eks_version)
AMP_ENDPOINT=$(terraform output -raw amp_endpoint)

echo ""
echo "✓ EKS cluster provisioned: $EKS_CLUSTER_NAME (v$EKS_VERSION, Auto Mode)"
echo ""

# ---------------------------------------------------------------
# Step 2: Configure kubectl
# ---------------------------------------------------------------
echo "▶ [2/5] Configuring kubectl context..."
echo ""

aws eks update-kubeconfig \
  --name "$EKS_CLUSTER_NAME" \
  --region "$REGION" \
  --alias "$EKS_CLUSTER_NAME"

echo "✓ kubectl configured for cluster: $EKS_CLUSTER_NAME"
echo ""

# ---------------------------------------------------------------
# Step 3: Bootstrap ArgoCD
# ---------------------------------------------------------------
echo "▶ [3/5] Bootstrapping ArgoCD..."
echo ""

cd "$ROOT_DIR/terraform/bootstrap"

terraform init -input=false

terraform plan \
  -var="cluster_name=$EKS_CLUSTER_NAME" \
  -var="region=$REGION" \
  -out=tfplan

terraform apply -auto-approve tfplan

echo ""
echo "✓ ArgoCD installed"
echo ""

# ---------------------------------------------------------------
# Step 4: Generate credentials (BEFORE ArgoCD syncs Langfuse)
#
# No secret values are committed to git. The credential Secrets are NOT part
# of the ArgoCD source at all (they were removed from the langfuse manifests),
# so ArgoCD never manages or reverts them. We create the namespaces and the
# Secrets here, before the root Application syncs, so the Langfuse pods find
# them on first boot and headless init seeds the project with the real keys
# (no placeholder race, and self-heal cannot overwrite them).
#
# The Langfuse project keys are generated once and used consistently in
# three places so ingestion works immediately:
#   1. langfuse-init-keys  → seeds the auto-created Langfuse project
#   2. langfuse-api-keys   → read by agents (Pattern 1) and the collector
#   3. LANGFUSE_AUTH_TOKEN → base64(publicKey:secretKey) for OTLP Basic auth
# ---------------------------------------------------------------
echo "▶ [4/5] Generating credentials (Langfuse, Postgres, ClickHouse, MinIO, Grafana)..."
echo ""

# Namespaces must exist before we create Secrets in them.
kubectl create ns observability 2>/dev/null || true
kubectl create ns agents 2>/dev/null || true

secret_exists() { kubectl get secret "$1" -n "$2" >/dev/null 2>&1; }

if secret_exists langfuse-secrets observability; then
  echo "  Credentials already exist; keeping them (re-run)."
  # Older deployments lack ENCRYPTION_KEY, which LLM-as-a-judge needs.
  if [ -z "$(kubectl get secret langfuse-secrets -n observability -o jsonpath='{.data.ENCRYPTION_KEY}')" ]; then
    kubectl patch secret langfuse-secrets -n observability --type merge \
      -p "{\"stringData\":{\"ENCRYPTION_KEY\":\"$(openssl rand -hex 32)\"}}" >/dev/null
    kubectl rollout restart deployment/langfuse-web deployment/langfuse-worker -n observability 2>/dev/null || true
    echo "  ✓ Added ENCRYPTION_KEY to langfuse-secrets"
  fi
else

rand()      { openssl rand -hex 24; }          # generic 48-char hex secret
rand_short(){ openssl rand -hex 8; }           # short suffix

# Langfuse project keys (follow the pk-lf-/sk-lf- convention)
LF_PUBLIC_KEY="pk-lf-$(rand_short)$(rand_short)"
LF_SECRET_KEY="sk-lf-$(rand)"
LF_AUTH_TOKEN=$(printf '%s:%s' "$LF_PUBLIC_KEY" "$LF_SECRET_KEY" | base64 | tr -d '\n')

# Backing-store credentials
PG_PASSWORD=$(rand)
CH_PASSWORD=$(rand)
NEXTAUTH_SECRET=$(rand)
LF_SALT=$(rand)
MINIO_USER="lf-$(rand_short)"
MINIO_PASSWORD=$(rand)
ADMIN_PASSWORD="$(rand_short)$(rand_short)Aa1!"   # satisfies complexity rules

DATABASE_URL="postgresql://langfuse:${PG_PASSWORD}@langfuse-postgres:5432/langfuse"
ENCRYPTION_KEY=$(openssl rand -hex 32)   # 256-bit; encrypts stored LLM connection keys

echo "  Writing Langfuse backing-store secret (langfuse-secrets)..."
kubectl create secret generic langfuse-secrets \
  -n observability \
  --from-literal=DATABASE_URL="$DATABASE_URL" \
  --from-literal=POSTGRES_PASSWORD="$PG_PASSWORD" \
  --from-literal=NEXTAUTH_SECRET="$NEXTAUTH_SECRET" \
  --from-literal=SALT="$LF_SALT" \
  --from-literal=CLICKHOUSE_PASSWORD="$CH_PASSWORD" \
  --from-literal=LANGFUSE_S3_EVENT_UPLOAD_ACCESS_KEY_ID="$MINIO_USER" \
  --from-literal=LANGFUSE_S3_EVENT_UPLOAD_SECRET_ACCESS_KEY="$MINIO_PASSWORD" \
  --from-literal=MINIO_ROOT_USER="$MINIO_USER" \
  --from-literal=MINIO_ROOT_PASSWORD="$MINIO_PASSWORD" \
  --from-literal=ENCRYPTION_KEY="$ENCRYPTION_KEY" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "  Writing Langfuse headless-init keys (langfuse-init-keys)..."
kubectl create secret generic langfuse-init-keys \
  -n observability \
  --from-literal=LANGFUSE_INIT_PROJECT_PUBLIC_KEY="$LF_PUBLIC_KEY" \
  --from-literal=LANGFUSE_INIT_PROJECT_SECRET_KEY="$LF_SECRET_KEY" \
  --from-literal=LANGFUSE_INIT_USER_PASSWORD="$ADMIN_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "  Writing Langfuse API keys (langfuse-api-keys) in both namespaces..."
for NS in observability agents; do
  kubectl create secret generic langfuse-api-keys \
    -n "$NS" \
    --from-literal=LANGFUSE_PUBLIC_KEY="$LF_PUBLIC_KEY" \
    --from-literal=LANGFUSE_SECRET_KEY="$LF_SECRET_KEY" \
    --from-literal=LANGFUSE_AUTH_TOKEN="$LF_AUTH_TOKEN" \
    --dry-run=client -o yaml | kubectl apply -f -
done
echo "✓ Credentials generated (admin password stored in langfuse-init-keys)"
fi

if ! secret_exists grafana-admin observability; then
  kubectl create secret generic grafana-admin -n observability \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="$(openssl rand -hex 16)" >/dev/null
  echo "✓ Grafana admin password generated (Secret grafana-admin)"
fi
echo ""

# ---------------------------------------------------------------
# Step 5: Deploy root ArgoCD Application
# ---------------------------------------------------------------
echo "▶ [5/5] Deploying ArgoCD root Application (syncs all workloads)..."
echo ""

# The root app's first comparison fails ("connection refused") if the repo
# server is not ready yet, and Argo CD only retries after ~3 minutes.
kubectl rollout status deployment/argocd-repo-server -n argocd --timeout=600s

kubectl apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: platform-root
  namespace: argocd
spec:
  project: default
  source:
    repoURL: $GIT_REPO_URL
    targetRevision: $GIT_TARGET_REVISION
    path: agent-evaluation-llm-judge-blog/gitops/root
    helm:
      parameters:
        - name: clusterName
          value: "$EKS_CLUSTER_NAME"
        - name: region
          value: "$REGION"
        # Thread the GitOps source through to the child apps so they sync
        # from the same repo/branch as this root app (from config.env).
        - name: gitops.repoURL
          value: "$GIT_REPO_URL"
        - name: gitops.targetRevision
          value: "$GIT_TARGET_REVISION"
        # Model alias agents send to Bifrost / Langfuse records (from config.env).
        - name: agents.modelAlias
          value: "$BIFROST_MODEL_ALIAS"
        # AMP workspace endpoint for the collector (remote write) and Grafana (query).
        - name: amp.endpoint
          value: "$AMP_ENDPOINT"
  destination:
    server: https://kubernetes.default.svc
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
EOF

echo "  Waiting for ArgoCD to sync all applications..."
kubectl annotate application platform-root -n argocd argocd.argoproj.io/refresh=hard --overwrite >/dev/null
sleep 10

echo ""
echo "  Waiting for Bifrost..."
kubectl wait --for=condition=available deployment/bifrost \
  -n observability --timeout=300s 2>/dev/null || \
kubectl wait --for=jsonpath='{.status.readyReplicas}'=1 statefulset/bifrost \
  -n observability --timeout=300s 2>/dev/null || echo "  (bifrost still syncing)"

# Seed Bifrost with Bedrock provider config and OTEL plugin.
# The Bifrost Helm chart deploys the binary but provider/plugin config
# must be injected via the API at runtime.
echo "  Seeding Bifrost with Bedrock provider and OTEL plugin..."
kubectl delete job/bifrost-seed-provider -n observability 2>/dev/null || true
kubectl apply -f "$ROOT_DIR/gitops/addons/bifrost/seed-provider-job.yaml"
kubectl wait --for=condition=complete job/bifrost-seed-provider \
  -n observability --timeout=300s 2>/dev/null && echo "  ✓ Bifrost seeded" \
  || echo "  ⚠ Bifrost seed job did not complete — check: kubectl logs job/bifrost-seed-provider -n observability"

echo ""
echo "  Waiting for Langfuse..."
kubectl wait --for=condition=available deployment -l app.kubernetes.io/name=langfuse \
  -n observability --timeout=600s 2>/dev/null || echo "  (langfuse still syncing)"

# ---------------------------------------------------------------
# Register a Langfuse model price so cost is computed for Bifrost-routed calls.
# Bifrost reports the model as BIFROST_MODEL_ALIAS (e.g.
# bedrock/us.anthropic.claude-sonnet-5), which Langfuse has no built-in price
# for — so cost stays $0 until we define it. We match on the exact alias and
# use the per-token prices from config.env. Idempotent: a 400 "already exists"
# is treated as success. Runs in-cluster (no port-forward) via a curl pod.
#
# The pod waits for Langfuse's HTTP API to actually respond before POSTing
# (langfuse-web can take several minutes to serve traffic, and the host-side
# `kubectl wait` above can time out while it is still booting). Without this
# in-pod health poll the POST fired too early and failed with curl code 000.
# ---------------------------------------------------------------
echo "  Registering Langfuse model price for '$BIFROST_MODEL_ALIAS'..."
LF_PK=$(kubectl get secret langfuse-api-keys -n observability -o jsonpath='{.data.LANGFUSE_PUBLIC_KEY}' | base64 -d)
LF_SK=$(kubectl get secret langfuse-api-keys -n observability -o jsonpath='{.data.LANGFUSE_SECRET_KEY}' | base64 -d)
kubectl delete pod langfuse-model-price -n observability --ignore-not-found >/dev/null 2>&1
# The alias + prices are passed as env vars; the regex matchPattern and the
# JSON payload are built INSIDE the pod shell (one quoting layer) so backslash
# escaping is unambiguous. '.' is regex-escaped there, JSON-safe. The pod polls
# /api/public/health until ready, then POSTs with retry/backoff.
cat <<EOP | kubectl apply -f - >/dev/null 2>&1
apiVersion: v1
kind: Pod
metadata:
  name: langfuse-model-price
  namespace: observability
spec:
  restartPolicy: Never
  containers:
    - name: curl
      image: curlimages/curl:8.5.0
      env:
        - { name: LF_PK,    value: "$LF_PK" }
        - { name: LF_SK,    value: "$LF_SK" }
        - { name: ALIAS,    value: "$BIFROST_MODEL_ALIAS" }
        - { name: IN_PRICE, value: "$MODEL_INPUT_PRICE_PER_TOKEN" }
        - { name: OUT_PRICE, value: "$MODEL_OUTPUT_PRICE_PER_TOKEN" }
      command:
        - sh
        - -c
        - |
          BASE="http://langfuse-web:3000"
          # 1. Wait for Langfuse to actually serve HTTP (up to ~10 min).
          i=0
          until curl -sf -o /dev/null "\$BASE/api/public/health"; do
            i=\$((i+1))
            if [ \$i -ge 120 ]; then echo "failed: langfuse health never ready"; exit 0; fi
            sleep 5
          done
          # 2. Build the matchPattern by escaping '.' in the alias — the only
          # regex metachar in Bedrock/Bifrost model ids. In JSON the backslash
          # must be doubled, so each '.' becomes '\\.' (JSON "\\." -> regex "\.").
          PATTERN=\$(printf '%s' "\$ALIAS" | sed 's/\./\\\\\\\\./g')
          PAYLOAD="{\"modelName\":\"\$ALIAS\",\"matchPattern\":\"(?i)^\${PATTERN}\$\",\"unit\":\"TOKENS\",\"inputPrice\":\$IN_PRICE,\"outputPrice\":\$OUT_PRICE}"
          echo "PAYLOAD=\$PAYLOAD"
          # 3. POST with retry/backoff; treat 2xx as created, "already exists" as success.
          j=0
          while [ \$j -lt 10 ]; do
            CODE=\$(curl -s -o /tmp/out -w "%{http_code}" -u "\$LF_PK:\$LF_SK" \
              -X POST "\$BASE/api/public/models" \
              -H "Content-Type: application/json" -d "\$PAYLOAD")
            BODY=\$(cat /tmp/out)
            if echo "\$CODE" | grep -q "^2"; then echo "created"; exit 0; fi
            if echo "\$BODY" | grep -qi "already exists"; then echo "exists"; exit 0; fi
            j=\$((j+1)); sleep 5
          done
          echo "failed code=\$CODE body=\$BODY"
EOP
# The pod self-waits for Langfuse (up to ~10 min), so give it a generous window.
kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/langfuse-model-price -n observability --timeout=720s >/dev/null 2>&1 || true
MP_RESULT=$(kubectl logs langfuse-model-price -n observability 2>/dev/null | tail -1)
case "$MP_RESULT" in
  created) echo "  ✓ Model price registered (input=$MODEL_INPUT_PRICE_PER_TOKEN output=$MODEL_OUTPUT_PRICE_PER_TOKEN per token)" ;;
  exists)  echo "  ✓ Model price already configured — skipped" ;;
  *)       echo "  ⚠ Model price registration result: ${MP_RESULT:-unknown} (cost may show \$0 until configured; add via Langfuse → Settings → Models)" ;;
esac
kubectl delete pod langfuse-model-price -n observability --ignore-not-found >/dev/null 2>&1

echo "  Waiting for agent pods..."
kubectl wait --for=condition=available deployment -l app.kubernetes.io/component=agent \
  -n agents --timeout=300s 2>/dev/null || echo "  (agents still syncing)"

echo ""
echo "✓ ArgoCD root application synced"
echo ""

# ---------------------------------------------------------------
# Summary
# ---------------------------------------------------------------
echo "============================================================"
echo " ✅ Setup complete!"
echo "============================================================"
echo ""
echo " Cluster:     $EKS_CLUSTER_NAME (EKS v$EKS_VERSION, Auto Mode)"
echo " Region:      $REGION"
echo " ArgoCD:      kubectl port-forward svc/argocd-server -n argocd 8080:443"
echo " Langfuse:    kubectl port-forward svc/langfuse-web -n observability 3000:3000"
echo " Grafana:     kubectl port-forward svc/grafana -n observability 3001:80"
echo " AMP:         $AMP_ENDPOINT"
echo ""
echo " ArgoCD manages all workloads:"
echo "   • agents (namespace: agents)"
echo "   • bifrost (namespace: observability) — shared LLM gateway"
echo "   • langfuse (namespace: observability)"
echo "   • otel-collector (namespace: observability) — metrics to AMP"
echo "   • eval-metrics, grafana (namespace: observability)"
echo ""
echo " Next: ./scripts/setup-agents.sh, then ./scripts/setup-evaluation.sh"
echo ""
