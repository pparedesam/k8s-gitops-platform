# k8s-gitops-platform

A reusable Helm chart and GitOps setup that runs Spring Boot services on Kubernetes the way production expects: probes, autoscaling, disruption budgets, zero-trust networking, dashboards and alerts — validated in CI on every commit.

[![CI](https://github.com/pparedesam/k8s-gitops-platform/actions/workflows/ci.yml/badge.svg)](https://github.com/pparedesam/k8s-gitops-platform/actions/workflows/ci.yml)
![Helm](https://img.shields.io/badge/Helm-3-0F1689)
![Kubernetes](https://img.shields.io/badge/Kubernetes-1.30-326CE5)
![Prometheus](https://img.shields.io/badge/Prometheus-Grafana-E6522C)

## Problem

Every new microservice tends to get its own copy-pasted manifests: missing startup probes that kill slow JVMs, no PodDisruptionBudget so node drains cause outages, secrets committed to Git, no dashboards until the first incident. This repo packages those lessons once — one chart, per-environment values, observability as code — and deploys [`fund-ledger-service`](https://github.com/pparedesam/fund-ledger-service) as the reference workload.

## Key decisions

1. **Three probes, each with a job** — `startupProbe` gives the JVM and Flyway up to 3 minutes; liveness and readiness then use Spring Boot's dedicated `/actuator/health/{liveness,readiness}` groups so a slow database takes the pod out of rotation instead of restarting it.
2. **Secure by default** — non-root UID 10001, `readOnlyRootFilesystem` with an `emptyDir` for `/tmp`, all capabilities dropped, `seccomp: RuntimeDefault`, no service-account token, and a default-deny `NetworkPolicy` that only opens DNS, same-release traffic, monitoring and the database.
3. **Secrets never live in the chart** — it only references an `existingSecret` (External Secrets in prod, a random one-off lab secret in kind).
4. **Graceful, safe rollouts** — `maxUnavailable: 0`, a `preStop` sleep before Spring's graceful shutdown, config checksum annotations to roll pods on ConfigMap changes, a PDB and zone spreading in prod, and HPA scale-down stabilisation to absorb JVM warm-up spikes.
5. **Scheduled checks as CronJobs from the same chart** — e.g. a `ledger-integrity` job verifies the ledger nets to zero every 15 minutes; a failed run fires an alert.
6. **Everything is validated before it reaches a cluster** — CI runs `helm lint --strict` and pipes `helm template` for every environment into `kubeconform -strict` (including CRDs such as `ServiceMonitor`, `PrometheusRule` and Argo CD `Application`).

## Architecture

```mermaid
flowchart LR
    Dev[git push] --> CI[GitHub Actions<br/>helm lint + kubeconform]
    Dev --> Argo[Argo CD<br/>dev: auto-sync · prod: manual]
    Argo --> Chart[charts/spring-service<br/>values-dev / values-prod]
    subgraph Cluster
      Chart --> Deploy[Deployment + HPA + PDB<br/>probes · non-root · read-only FS]
      Chart --> Cron[CronJob<br/>ledger-integrity]
      Chart --> NP[NetworkPolicy]
      Deploy --> DB[(PostgreSQL)]
      Cron --> Deploy
      Prom[Prometheus<br/>ServiceMonitor + rules] -->|/actuator/prometheus| Deploy
      Prom --> Graf[Grafana dashboard]
      Prom --> AM[Alertmanager]
    end
```

```
charts/spring-service/   Helm chart (+ values-dev.yaml, values-prod.yaml)
observability/           Grafana dashboard JSON, PrometheusRule alerts, kube-prometheus-stack values
argocd/                  Argo CD Applications per environment
scripts/                 kind-up.sh, kind cluster config, lab PostgreSQL
```

**Alerts:** high 5xx ratio (>5% for 5m), p95 latency >1s, scrape target down, pod restarting (>2 in 15m), JVM heap >90%, scheduled check failed.
**Dashboard:** request rate, error ratio, p50/p95/p99 latency by endpoint, orders per minute, heap, GC pauses, CPU, threads, Hikari pool, restarts.

## Run it

Requires `docker`, `kind`, `kubectl` and `helm`.

```bash
./scripts/kind-up.sh                                        # 3-node kind cluster + kube-prometheus-stack + service
LOCAL_IMAGE_DIR=../fund-ledger-service ./scripts/kind-up.sh # same, building the service image locally

kubectl -n fund-ledger port-forward svc/fund-ledger-service 8080:8080
curl localhost:8080/actuator/health/readiness
kubectl -n monitoring port-forward svc/kps-grafana 3000:80  # dashboard "Spring Service Overview"
```

Validate without a cluster, exactly like CI:

```bash
helm lint charts/spring-service --strict -f charts/spring-service/values-prod.yaml
helm template fund-ledger charts/spring-service -f charts/spring-service/values-prod.yaml \
  | kubeconform -strict -summary -schema-location default \
      -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
```

## Tech stack

Kubernetes · Helm 3 · Argo CD · kind · Prometheus Operator (kube-prometheus-stack) · Grafana · GitHub Actions · kubeconform · Bash

## What I'd add next

- Progressive delivery with Argo Rollouts (canary gated on the error-rate and p95 queries already used by the alerts).
- Kyverno policies enforcing the same security baseline on every namespace, not just this chart.
- SLO burn-rate alerts (multi-window) derived from an SLO definition instead of static thresholds.
