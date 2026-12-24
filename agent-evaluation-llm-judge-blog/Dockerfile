FROM python:3.12-slim

WORKDIR /app

# Apply OS security patches from the base image's distro (Debian).
# The python:3.12-slim base can ship packages (e.g. util-linux) with known
# CVEs; upgrading at build time pulls the patched versions.
RUN apt-get update \
    && apt-get upgrade -y \
    && rm -rf /var/lib/apt/lists/*

COPY image-build/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# Copy all agent code (shared + individual agents) and the metrics exporter
COPY agents/ ./agents/
COPY metrics/ ./metrics/

# APP_MODULE picks which FastAPI app this image runs, e.g.
#   agents.support_agent.app   or   metrics.exporter.app
ARG APP_MODULE=agents.support_agent.app
ENV APP_MODULE=${APP_MODULE}

# PYTHONPATH=/app ensures `from agents.shared.otel_bootstrap import init_telemetry` resolves
ENV PYTHONPATH=/app

# Defaults — overridden by K8s deployment env vars at runtime
ENV BIFROST_ENDPOINT=http://bifrost.observability:8080
ENV BIFROST_MODEL_ALIAS=bedrock/us.anthropic.claude-sonnet-5

EXPOSE 8080

# Listens on all interfaces inside the pod; reachable only through a ClusterIP Service.
CMD ["sh", "-c", "uvicorn ${APP_MODULE}:app --host 0.0.0.0 --port 8080"]
