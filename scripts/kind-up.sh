#!/usr/bin/env bash
# Creates a local kind cluster with kube-prometheus-stack and deploys the service with the dev values.
#
#   ./scripts/kind-up.sh                       # uses the published image
#   LOCAL_IMAGE_DIR=../fund-ledger-service ./scripts/kind-up.sh   # builds and loads a local image
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-gitops-lab}"
NAMESPACE="${NAMESPACE:-fund-ledger}"
RELEASE="${RELEASE:-fund-ledger}"
IMAGE_REPO="ghcr.io/pparedesam/fund-ledger-service"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

for bin in kind kubectl helm docker; do
  command -v "$bin" >/dev/null || { echo "missing required tool: $bin" >&2; exit 1; }
done

if kind get clusters | grep -qx "$CLUSTER_NAME"; then
  log "Reusing kind cluster '$CLUSTER_NAME'"
else
  log "Creating kind cluster '$CLUSTER_NAME'"
  kind create cluster --name "$CLUSTER_NAME" --config "$ROOT/scripts/kind-config.yaml" --wait 120s
fi
kubectl config use-context "kind-$CLUSTER_NAME" >/dev/null

log "Installing kube-prometheus-stack"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update prometheus-community >/dev/null
helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  --namespace monitoring --create-namespace \
  --values "$ROOT/observability/kube-prometheus-stack-values.yaml" \
  --wait --timeout 10m

log "Loading alert rules and Grafana dashboard"
kubectl apply -f "$ROOT/observability/alerts/"
kubectl -n monitoring create configmap spring-service-dashboard \
  --from-file="$ROOT/observability/grafana/spring-service-overview.json" \
  --dry-run=client -o yaml \
  | kubectl label --local -f - grafana_dashboard=1 -o yaml \
  | kubectl apply -f -

log "Preparing namespace '$NAMESPACE' with a lab database"
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
# Created once: re-runs keep the password the running database was initialised with.
if ! kubectl -n "$NAMESPACE" get secret fund-ledger-db >/dev/null 2>&1; then
  kubectl -n "$NAMESPACE" create secret generic fund-ledger-db \
    --from-literal=DB_USER=fundledger \
    --from-literal=DB_PASSWORD="$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')"
fi
kubectl apply -f "$ROOT/scripts/dev/postgres.yaml"
kubectl -n "$NAMESPACE" rollout status deploy/postgres --timeout 180s

if [[ -n "${LOCAL_IMAGE_DIR:-}" ]]; then
  log "Building image from $LOCAL_IMAGE_DIR and loading it into kind"
  docker build -t "$IMAGE_REPO:latest" "$LOCAL_IMAGE_DIR"
  kind load docker-image "$IMAGE_REPO:latest" --name "$CLUSTER_NAME"
fi

log "Deploying $RELEASE"
helm upgrade --install "$RELEASE" "$ROOT/charts/spring-service" \
  --namespace "$NAMESPACE" \
  --values "$ROOT/charts/spring-service/values-dev.yaml" \
  --wait --timeout 5m

cat <<MSG

Ready.
  API:        kubectl -n $NAMESPACE port-forward svc/fund-ledger-service 8080:8080
  Grafana:    kubectl -n monitoring port-forward svc/kps-grafana 3000:80        (admin / admin)
  Prometheus: kubectl -n monitoring port-forward svc/kps-kube-prometheus-stack-prometheus 9090:9090
  Tear down:  kind delete cluster --name $CLUSTER_NAME
MSG
