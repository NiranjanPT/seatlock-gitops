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
```

## Layout
| Path | What |
|---|---|
| `charts/seatlock/` | The Helm chart: the five Spring services + the nginx web front end, and (dev) PostgreSQL, Redis, Kafka, MinIO, Mailpit |
| `charts/seatlock/values.yaml` | Defaults, every value documented |
| `charts/seatlock/values-dev.yaml` | minikube: images from the local Nexus (`nexus:8092`), TLS on `seatlock.local`. **`global.image.tag` is set by CI** |
| `charts/seatlock/values-aws.yaml` | k3s on EC2: a **skeleton** until P16 (it renders and validates; nothing deploys it yet) |
| `argocd/root.yaml` | App of apps, applied once by `make argocd-up`; syncs everything in `argocd/apps/` |
| `argocd/apps/seatlock-dev.yaml` | The chart + `values-dev.yaml` → namespace `seatlock-dev` |
| `bootstrap/argocd/` | ArgoCD's own Helm values and pinned chart version (`versions.env`) |
| `scripts/validate.sh` | `helm lint --strict` + `helm template` + `kubeconform -strict` for every values combination |
| `Jenkinsfile` | Runs `validate.sh` for every branch (Jenkins job `seatlock-gitops`) |

## Chart design in one screen
- **Images**: `<global.image.registry>/<prefix>/<name>:<global.image.tag>`. The tag is always a commit sha, never
  `main-latest`, so a rollback is a `git revert` of the bump commit.
- **One value each**:
  - `publicUrl` → the ingress host, nginx's CSP (`ws://`/`wss://`), and `REFRESH_COOKIE_SECURE` (true for https);
  - `s3.publicEndpoint` → presigned poster URLs (catalog), the CSP, and the S3 ingress host;
  - `allowedOrigins` (default `publicUrl`) → gateway CORS, booking's WebSocket origins, and MinIO's CORS.
- **Secrets are never in git.** The chart only names existing Secrets (`seatlock-jwt`, `seatlock-db`, `seatlock-s3`,
  `seatlock-admin`, `seatlock-registry`, `seatlock-tls`), created by `seatlock/scripts/k8s-secrets.sh` and
  `k8s-tls.sh`; External Secrets replaces them in P17.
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
  does not enforce them, and on for k3s. ServiceMonitors behind `serviceMonitor.enabled` (P15).

## Check a change
```bash
scripts/validate.sh          # uses helm/kubeconform from PATH, else their pinned images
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
