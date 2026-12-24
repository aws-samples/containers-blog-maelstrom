# Continuous agent evaluation with LLM-as-a-judge on Amazon EKS

Companion code for the AWS Containers blog post
**"From Traces to Quality Scores: Continuous Agent Evaluation on Amazon EKS"**.

Agents running on Amazon EKS send OpenTelemetry traces to Langfuse. A judge
model on Amazon Bedrock (Amazon Nova Pro, through the Bifrost gateway) scores a
sample of those traces on four evaluators. A small exporter turns the scores
into pass ratios in Amazon Managed Service for Prometheus, and Grafana charts
them per agent and evaluator. No dataset and no agent code changes are needed
to turn evaluation on: it runs on the traces the agents already emit.

This builds on [Observability patterns for AI agents on Amazon EKS](../otel-agent-observability-patterns-blog).

## Quick start

```bash
# 1. Review config.env (Region, cluster name, agent model, Git source)
vi config.env

# 2. Infrastructure: VPC, EKS Auto Mode, AMP, Argo CD, Langfuse, Bifrost, OTel Collector, Grafana (~25 min)
./scripts/setup-infra.sh

# 3. Build and deploy the agents and the metrics exporter
./scripts/setup-agents.sh
./scripts/verify-observability.sh   # optional: pods up, one test request, trace in Langfuse

# 4. Turn on evaluation from evaluation/evaluation.yaml
./scripts/setup-evaluation.sh

# 5. Send traffic and check the scores
./scripts/generate-traffic.sh support-agent
./scripts/generate-traffic.sh orchestrator-agent 2
./scripts/verify-evaluation.sh

# Clean up
./scripts/teardown.sh
```

Argo CD deploys from Git. If you change anything under `gitops/`, commit and
push to the repository and branch set by `GIT_REPO_URL` and
`GIT_TARGET_REVISION` in `config.env`.

## Prerequisites

- An AWS account with Amazon Bedrock access in `us-west-2` to Claude Sonnet 5
  (agents) and Amazon Nova Pro (judge). Claude Haiku 4.5 is the optional
  alternative judge.
- AWS CLI v2, kubectl, Terraform >= 1.5, Git, and Docker (or Podman or Finch)
- Python 3 with PyYAML (`pip install pyyaml`) for `setup-evaluation.sh`
- To change anything under `gitops/`, fork this repository and set `GIT_REPO_URL` and
  `GIT_TARGET_REVISION` in `config.env` to your fork and branch (Argo CD deploys from Git)

## What gets deployed

| Component | Purpose |
|---|---|
| Amazon EKS Auto Mode (v1.35) | Runs every component; Pod Identity for AWS access |
| Argo CD | GitOps delivery of all workloads |
| Agents (Strands Agents SDK) | `support-agent` (scenario 1); `orchestrator-agent` and `returns-specialist` (scenario 2) |
| Bifrost | LLM gateway: agent calls (Claude Sonnet) and judge calls (Nova Pro) to Amazon Bedrock |
| Langfuse v3 | Traces, plus the LLM-as-a-judge evaluators and evaluation rules |
| `eval-exporter` | Reads judge scores from Langfuse and exposes `agent_eval_*` metrics |
| OTel Collector | Scrapes the exporter and remote-writes to AMP with SigV4 |
| Amazon Managed Service for Prometheus | Stores the evaluation metrics |
| Grafana | "Agent Evaluation" dashboard, querying AMP with SigV4 |

## How evaluation is configured

`evaluation/evaluation.yaml` is the single source of truth:

```yaml
judge: judge-default              # Amazon Nova Pro via Bifrost
agents:
  - name: support-agent
    sampling: 1                   # score every trace (smoke test)
    strictness: medium
    evaluators:
      - goal-completion
      - helpfulness
      - name: safety
        strictness: high          # per-evaluator override
      - tool-use
  - name: orchestrator-agent
    coverage: high                # about 50% of traces
    evaluators: [goal-completion, helpfulness, safety, tool-use]
  - name: returns-specialist
    coverage: high
    evaluators: [goal-completion, tool-use]
```

`./scripts/setup-evaluation.sh` applies it through the Langfuse public API. It
creates the judge connection, one evaluator per prompt in
`evaluation/evaluators/`, and one evaluation rule per agent and evaluator. It
also writes the strictness thresholds to the `eval-thresholds` ConfigMap. Re-run
it after any edit; it updates the existing rules in place.

- **Sampling and coverage** decide how many traces are judged. This is the cost
  setting: each evaluator is one judge call per sampled trace.
- **Strictness** is the pass bar the exporter applies to the 0–1 scores. Changing
  it adds no judge calls.

Each agent request produces a `<agent>.request` span that holds the user's
query, the final answer, the available tools and the tool calls made. The
evaluation rules target that span, so in the multi-agent scenario the
orchestrator and the specialist are scored separately within one trace.

## Metrics

| Metric | Meaning |
|---|---|
| `agent_eval_pass_ratio{agent,evaluator}` | Share of scores at or above the threshold (rolling 60 min) |
| `agent_eval_score_avg{agent,evaluator}` | Mean 0–1 score |
| `agent_eval_scores_in_window{agent,evaluator}` | Number of scores in the window |
| `agent_eval_threshold{agent,evaluator}` | Strictness threshold applied |
| `agent_eval_scores_total{agent,evaluator,result}` | Counter of pass and fail scores |
| `agent_eval_last_score_timestamp_seconds{agent,evaluator}` | Newest score; alert if it goes stale |

## Accessing the consoles

All services are ClusterIP only. Use port-forwarding (it binds to localhost):

```bash
# Langfuse: traces, scores, judge reasoning
kubectl port-forward svc/langfuse-web -n observability 3000:3000
#   user: admin@agent-observability.local
#   password: kubectl get secret langfuse-init-keys -n observability -o jsonpath='{.data.LANGFUSE_INIT_USER_PASSWORD}' | base64 -d

# Grafana: Agent Evaluation dashboard
kubectl port-forward svc/grafana -n observability 3001:80
#   user: admin
#   password: kubectl get secret grafana-admin -n observability -o jsonpath='{.data.admin-password}' | base64 -d

# Argo CD
kubectl port-forward svc/argocd-server -n argocd 8080:443
```

## Structure

```
├── config.env                 # Central configuration
├── Dockerfile                 # One image for all agents and the exporter (APP_MODULE selects the app)
├── agents/
│   ├── shared/                # OTel bootstrap, shared request runtime, demo store data
│   ├── support_agent/         # Scenario 1: lookup_order + search_products
│   ├── orchestrator_agent/    # Scenario 2: lookup_order + ask_returns_specialist (HTTP)
│   └── returns_specialist/    # Scenario 2: get_return_policy + check_return_eligibility
├── evaluation/
│   ├── evaluation.yaml        # Judges, coverage, strictness, per-agent evaluators
│   ├── evaluators/            # goal-completion, helpfulness, safety, tool-use prompts
│   ├── prompts/               # Test traffic (includes a prompt meant to fail safety)
│   └── apply.py               # Applies evaluation.yaml through the Langfuse API
├── metrics/exporter/          # Langfuse scores -> agent_eval_* Prometheus metrics
├── gitops/
│   ├── root/                  # Argo CD app-of-apps
│   └── addons/                # agents, bifrost, langfuse, metrics (exporter + dashboard)
├── terraform/
│   ├── cluster/               # VPC, EKS Auto Mode, Bifrost IAM, AMP + Pod Identity roles
│   └── bootstrap/             # Argo CD, gp3 StorageClass
└── scripts/                   # setup-*, generate-traffic, verify-*, teardown
```

## Security notes

- **No public endpoints.** Every service (agents, Bifrost, Langfuse, Grafana,
  Argo CD) is a ClusterIP Service. Reach the consoles with `kubectl
  port-forward`, which binds to localhost. Don't expose them with a
  LoadBalancer or Ingress without adding authentication. The Bifrost dashboard
  in particular has no login of its own in this sample.
- **No credentials in Git.** `setup-infra.sh` generates the Langfuse, Postgres,
  ClickHouse, MinIO and Grafana credentials and stores them as Kubernetes
  Secrets. Re-runs keep the existing values.
- **Least-privilege AWS access through EKS Pod Identity.** Only Bifrost can call
  Amazon Bedrock. The OTel Collector can only remote-write to the sample's AMP
  workspace, and Grafana can only query it. The agents and the exporter have no
  AWS permissions.
- **Judge connection allowlist.** Langfuse blocks LLM connections to private
  addresses (SSRF protection). The sample allows only the in-cluster Bifrost
  hostname (`LANGFUSE_LLM_CONNECTION_WHITELISTED_HOST`). `ENCRYPTION_KEY`
  encrypts the stored connection.
- **Data sent to the judge.** Evaluators receive the user's request, the
  agent's answer and its tool calls. Apply the same data-handling and redaction
  rules you use for traces. The judge runs on Amazon Bedrock in your account.
- **EKS API endpoint.** The cluster endpoint is public (IAM-authenticated), as in
  the observability patterns sample. Restrict it with
  `cluster_endpoint_public_access_cidrs` in `terraform/cluster/main.tf` if needed.
- **Demo scope.** Single replicas, in-cluster Postgres/ClickHouse/MinIO with
  EBS volumes. Langfuse is pinned to the tested version (3.227.1); review image
  versions before production use, use managed data stores, and run 2+ replicas.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Agents return HTTP 500; Bifrost logs `virtual_key_required` | Bifrost v1.6.x turns virtual-key enforcement back on when its pod restarts. Run `./scripts/reseed-bifrost.sh`. |
| No scores; worker logs `LLM base URL validation blocked` | The Langfuse worker started before it had the Bifrost allowlist. `setup-evaluation.sh` restarts it; or run `kubectl rollout restart deploy/langfuse-worker -n observability`. |
| Pods restart during a demo | EKS Auto Mode consolidates underused nodes. The sample's single-replica pods carry `karpenter.sh/do-not-disrupt: "true"`; for production, run 2+ replicas with a PodDisruptionBudget instead. |
| Langfuse sign-in redirects to an unknown host | `NEXTAUTH_URL` must match how you reach Langfuse (`http://localhost:3000` with the port-forward above). |

## Cleanup

```bash
./scripts/teardown.sh
```

This deletes the workloads, the ECR repositories, and the Terraform stacks (EKS,
VPC, AMP workspace, IAM roles).

## References

- [Langfuse LLM-as-a-judge](https://langfuse.com/docs/evaluation/evaluation-methods/llm-as-a-judge)
- [Strands Agents SDK](https://strandsagents.com)
- [Bifrost LLM gateway](https://github.com/maximhq/bifrost)
- [Amazon Managed Service for Prometheus](https://docs.aws.amazon.com/prometheus/)
