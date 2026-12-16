# seatlock-gitops

What runs where, for [SeatLock](https://github.com/NiranjanPT/seatlock). ArgoCD watches this repository and makes the
cluster match it; nobody deploys with `kubectl apply` or `helm install` by hand.

```
seatlock (app repo) ──Jenkins: build, test, scan, push images to Nexus──► gitopsBump: commit the new image tag
                                                                                │
                                         seatlock-gitops (this repo) ◄──────────┘   chore(dev): seatlock <sha>
                                                     │ ArgoCD polls every 3 min
                                                     ▼
                                   minikube: namespace seatlock-dev (auto-sync, prune, self-heal)
                                             namespace monitoring  (Prometheus, Alertmanager → Slack, Grafana, Loki, Alloy)
```

## Layout
| Path | What |
|---|---|
| `charts/seatlock/` | The Helm chart: the five Spring services + the nginx web front end, and (dev) PostgreSQL, Redis, Kafka, MinIO, Mailpit |
| `charts/seatlock/values.yaml` | Defaults, every value documented |
| `charts/seatlock/values-dev.yaml` | minikube: images from the local Nexus (`nexus:8092`), TLS on `seatlock.local`. **`global.image.tag` is set by CI** |
| `charts/seatlock/values-aws.yaml` | prod, k3s on EC2: ECR images, Traefik, NetworkPolicy, External Secrets. **`global.image.tag` is set by the prod approval in CI** |
| `argocd/root.yaml` | App of apps, applied once by `make argocd-up`; syncs everything in `argocd/apps/` |
| `argocd/apps/seatlock-dev.yaml` | The chart + `values-dev.yaml` → namespace `seatlock-dev` |
| `argocd/apps/monitoring.yaml` | kube-prometheus-stack (pinned chart) + `monitoring/kube-prometheus-stack.yaml` → namespace `monitoring` (release `monitoring`) |
| `argocd/apps/loki.yaml`, `alloy.yaml` | Loki (monolithic, filesystem, 48 h) and Alloy (pod logs → Loki), pinned charts + `monitoring/*.yaml` |
| `monitoring/` | The platform's values: what is scraped, retention, Alertmanager routing to Slack, Grafana (login only from a Secret) |
| `charts/seatlock/templates/monitoring/`, `charts/seatlock/dashboards/` | SeatLock's alert rules (PrometheusRule, each with a runbook link) and six Grafana dashboards (JSON → ConfigMaps) |
| `tests/rules/` | `promtool test rules`: each alert fires on its failure, stays quiet when healthy, renders the exact Slack text |
| `argocd/aws/` | The same pattern for AWS: `root.yaml` (applied by Ansible) → `apps/` (`external-secrets`, `seatlock-prod`); `optional/` = monitoring, off |
| `platform/external-secrets/` | External Secrets Operator on AWS: chart values, the ClusterSecretStore (SSM Parameter Store, instance profile) and its NetworkPolicy |
| `bootstrap/argocd/` | ArgoCD's own Helm values and pinned chart version (`versions.env`) |
| `scripts/validate.sh` | `helm lint --strict` + `helm template` (our chart, every values combination, and the pinned platform charts) + `kubeconform -strict` + `promtool check/test rules` + `amtool check-config` |
| `Jenkinsfile` | Runs `validate.sh`'s four steps for every branch, each in its pinned image (Jenkins job `seatlock-gitops`) |

## Chart design in one screen
- **Images**: `<global.image.registry>/<prefix>/<name>:<global.image.tag>`. The tag is always a commit sha, never
  `main-latest`, so a rollback is a `git revert` of the bump commit.
- **One value each**:
  - `publicUrl` → the ingress host, nginx's CSP (`ws://`/`wss://`), and `REFRESH_COOKIE_SECURE` (true for https);
  - `s3.publicEndpoint` → presigned poster URLs (catalog), the CSP, and the S3 ingress host;
  - `allowedOrigins` (default `publicUrl`) → gateway CORS, booking's WebSocket origins, and MinIO's CORS.
- **Secrets are never in git.** The chart only names existing Secrets (`seatlock-jwt`, `seatlock-db`, `seatlock-s3`,
  `seatlock-admin`, `seatlock-registry`, `seatlock-tls`). On minikube `seatlock/scripts/k8s-secrets.sh` and
  `k8s-tls.sh` create them; on AWS (`externalSecrets.enabled`) External Secrets fills them from SSM Parameter Store.
  - After a value changed, `secrets.<name>.revision` + 1 rolls exactly the services that use it (seatlock
    `docs/runbooks.md`, "Rotating a secret").
  - ESO's validating webhook is off: a wrong ExternalSecret or ClusterSecretStore is **not rejected at admission**.
    `scripts/validate.sh` (kubeconform) and the ArgoCD sync status are the guard.
- **Hardening**:
  - non-root (uid 10001 Java, 101 nginx), read-only root filesystem with `emptyDir` for what must be written,
    no capabilities, no privilege escalation, seccomp `RuntimeDefault`;
  - no ServiceAccount token, no service-link variables.
  - Kafka is the one exception: its root filesystem stays writable, because its start script writes its config
    in place.
- **Probes**: `startupProbe` + liveness on `/actuator/health/liveness`, readiness on `/actuator/health/readiness`;
  nginx on `/healthz`.
- **booking-service autoscales** (HPA on CPU, 1–2 replicas): its sweeper, outbox relay and WebSocket fan-out are
  safe on several replicas.
- **Ordering**: infra is sync wave −1, apps wave 0. Kafka is healthy before booking/notification create their
  topics; the MinIO bucket is created by a PostSync hook. No seed data and no cache flush: every environment starts
  empty except the bootstrap admin.
- **NetworkPolicies** (default deny + the real flows) behind `networkPolicy.enabled`: off on minikube, whose CNI
  does not enforce them, and on for k3s.

## Monitoring in one screen (P15)
- **Metrics:** kube-prometheus-stack scrapes the five services' `/actuator/prometheus` (ServiceMonitor `seatlock`),
  exporters for PostgreSQL (read-only role `seatlock_monitor`), Redis and Kafka (`infra.exporters`), kube-state-metrics,
  node-exporter, the kubelet/cAdvisor and itself. Off, with reasons in the values file: minikube's control plane
  (bound to 127.0.0.1, permanently down) and the API server (the largest series source, not ours to operate).
- **Sized for a 7 GiB node:** one replica each, 30 s scrapes, Prometheus 2 days / 1.5 GB, Loki 48 h, no Loki caches,
  gateway or canary, Alloy as one non-root Deployment that tails logs through the API (no hostPath).
- **Alerts** (`templates/monitoring/prometheusrule.yaml`, `monitoring.rules.enabled`): availability (service down or
  missing, Redis down, breaker not closed, rate limiter failing open), RED (5xx ratio, p95 per service and per gateway
  route, checkout p95), messaging (outbox age, dead letters, consumer lag, refunds), Kubernetes (restarts, OOMKilled,
  HPA at max or without metrics, disk, PVC). Every alert has `severity`, `summary`, `description` and a `runbook_url`
  (seatlock `docs/runbooks.md`). Alertmanager sends FIRING and RESOLVED to Slack #seatlock-alerts with the bot token
  from the Secret `alertmanager-slack`.
- **Dashboards** (`dashboards/*.json`, `monitoring.dashboards.enabled`): Overview (RED), Booking business, JVM,
  Kafka & outbox, Infrastructure, Logs by correlationId. The template refuses invalid JSON and duplicate uids.
- **Logs:** Alloy ships seatlock-dev's and ingress-nginx's pod logs to Loki; labels are only namespace, app,
  container, pod and level, while `correlationId` and `logger` are structured metadata (one stream per request id
  would explode the index).
- **Secrets:** `grafana-admin`, `alertmanager-slack` (namespace monitoring) and `seatlock-db-monitor` (seatlock-dev),
  created by `seatlock/scripts/monitoring-secrets.sh`; never in git.
- **Grafana:** https://grafana.seatlock.local (anonymous access and sign-up off). Prometheus and Alertmanager have no
  Ingress: `kubectl -n monitoring port-forward svc/prometheus-operated 9090` / `svc/alertmanager-operated 9093`.

## Check a change
```bash
scripts/validate.sh          # all four steps; tools from PATH, else their pinned images
```

## ArgoCD admin password
First login: `argocd admin initial-password -n argocd` prints the generated password, valid only until it is changed.
Then `argocd login argocd.seatlock.local --grpc-web --username admin`, `argocd account update-password`, and
`kubectl -n argocd delete secret argocd-initial-admin-secret`.

**Reset (forgotten password, or the initial secret does not work, e.g. already deleted):** ArgoCD keeps the admin
password as a bcrypt hash in the Secret `argocd-secret`; replace it there.
```bash
read -rs -p 'New ArgoCD admin password: ' PW; echo
# bcrypt hash (cost 10). The CLI takes the password as an argument: on this single-user laptop it is visible in `ps`
# for a moment only; on a shared machine use `htpasswd -niBC 10 ''` (apache2-utils), which reads it from stdin.
HASH=$(argocd account bcrypt --password "$PW"); unset PW
kubectl -n argocd patch secret argocd-secret --type merge \
  -p "{\"stringData\":{\"admin.password\":\"$HASH\",\"admin.passwordMtime\":\"$(date -u +%FT%TZ)\"}}"
unset HASH
```
A new `admin.passwordMtime` invalidates every session issued before it. `make argocd-up` (helm upgrade) keeps the
reset password: the chart renders `argocd-secret` without data keys, and Helm's three-way merge leaves keys that only
exist in the cluster alone.
