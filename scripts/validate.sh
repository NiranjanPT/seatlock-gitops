#!/bin/sh
# Validates everything ArgoCD deploys from this repository, offline from any cluster:
#   1. render:       `helm lint --strict` + `helm template` of the seatlock chart for every values combination we deploy
#                    or will deploy, and of the platform charts (kube-prometheus-stack, Loki, Alloy, External Secrets)
#                    at the versions pinned in argocd/ with our values (monitoring/, platform/). Also extracts SeatLock's alert
#                    rules and the Alertmanager configuration for steps 3 and 4. The dashboards are checked here too:
#                    the chart's template fails on invalid JSON, a missing uid or a uid used twice.
#   2. check:        kubeconform -strict on everything rendered, against the Kubernetes 1.37 schemas and the CRD schemas
#                    (ServiceMonitor, PrometheusRule, Prometheus, Alertmanager, Application, ExternalSecret,
#                    ClusterSecretStore), all pinned to a commit. For External Secrets this is THE check: its own
#                    validating webhook is off in the cluster (platform/external-secrets/values.yaml)
#   3. rules:        promtool check rules + promtool test rules (tests/rules/*.yaml): every alert fires on its failure,
#                    stays quiet on the healthy case and renders the exact Slack text
#   4. alertmanager: amtool check-config on the rendered Alertmanager configuration and its Slack template
#
#   scripts/validate.sh                                    # all four (local: tools from PATH, else their pinned images)
#   scripts/validate.sh render|check|rules|alertmanager    # one step (CI: each inside its pinned image)
#
# POSIX sh on purpose: CI runs it inside the alpine/busybox-based tool images, which have no bash.
set -eu

cd "$(dirname "$0")/.."
CHART=charts/seatlock
OUT=build/validate
# The clusters' Kubernetes version: minikube v1.37.0, k3s v1.37.3+k3s1 on AWS (P16): same minor
K8S_VERSION=1.37.0
HELM_IMAGE=alpine/helm:4.3.2@sha256:a3b9d617c0c30a6c488cebb429c4ba83995a26dc2184599af5fd408a361b2e67
KUBECONFORM_IMAGE=ghcr.io/yannh/kubeconform:v0.8.0-alpine@sha256:6b90a5f23d846140ce0194fe050b1995e546eba938f3a6bf10c039dd5e24588f
# The Prometheus and Alertmanager versions kube-prometheus-stack 94.5.0 deploys (busybox variants: CI needs a shell)
PROMETHEUS_IMAGE=quay.io/prometheus/prometheus:v3.16.0@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd
ALERTMANAGER_IMAGE=quay.io/prometheus/alertmanager:v0.35.1@sha256:03d4e362b9948eee910802ddac55f9175b320862a2de1fdef5206c3213875a09
# Schemas pinned by commit (yannh/kubernetes-json-schema 2026-11-25, datreeio/CRDs-catalog 2026-12-02)
K8S_SCHEMAS='https://raw.githubusercontent.com/yannh/kubernetes-json-schema/e62c03bd5a52fd34ff6ac28d083e2a300e0ae7c1/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json'
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/a156431e79b70bc42c4a280a90abc1d5f1045e69/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

# Use the tool from PATH, or run its pinned image with this directory mounted (local machines without the tool)
run_helm() {
    if command -v helm >/dev/null 2>&1; then helm "$@"
    else docker run --rm --network host -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$PWD:/w" -w /w "$HELM_IMAGE" "$@"; fi
}
run_kubeconform() {
    if command -v kubeconform >/dev/null 2>&1; then kubeconform "$@"
    else docker run --rm -u "$(id -u):$(id -g)" -v "$PWD:/w" -w /w --entrypoint /kubeconform "$KUBECONFORM_IMAGE" "$@"; fi
}
run_promtool() { # $1 = working directory (relative to the repository), then promtool's arguments
    dir="$1"; shift
    if command -v promtool >/dev/null 2>&1; then (cd "$dir" && promtool "$@")
    else docker run --rm -u "$(id -u):$(id -g)" -v "$PWD:/w:ro" -w "/w/$dir" --entrypoint /bin/promtool "$PROMETHEUS_IMAGE" "$@"; fi
}
run_amtool() {
    if command -v amtool >/dev/null 2>&1; then amtool "$@"
    else docker run --rm -u "$(id -u):$(id -g)" -v "$PWD:/w:ro" -w /w --entrypoint /bin/amtool "$ALERTMANAGER_IMAGE" "$@"; fi
}

# name|namespace|helm arguments. values.yaml alone has no image tag (CI sets it per environment): a dummy one.
# Each case renders into the namespace its ArgoCD Application deploys to (Traefik middleware names contain it).
CASES='default|seatlock-dev|--set global.image.tag=0000000
dev|seatlock-dev|-f charts/seatlock/values-dev.yaml
aws|seatlock-prod|-f charts/seatlock/values-aws.yaml
aws-monitoring|seatlock-prod|-f charts/seatlock/values-aws.yaml --set serviceMonitor.enabled=true --set monitoring.rules.enabled=true --set networkPolicy.monitoringNamespace=monitoring
dev-networkpolicy|seatlock-dev|-f charts/seatlock/values-dev.yaml --set networkPolicy.enabled=true --set networkPolicy.monitoringNamespace=monitoring --set networkPolicy.loadTestNamespace=seatlock-loadtest --set infra.exporters.enabled=true
dev-monitoring|seatlock-dev|-f charts/seatlock/values-dev.yaml --set serviceMonitor.enabled=true --set infra.exporters.enabled=true --set monitoring.rules.enabled=true --set monitoring.dashboards.enabled=true'

# A scalar of an ArgoCD Application file (first occurrence): app_field <file> <key>
app_field() { sed -n "s/^[[:space:]]*\(-[[:space:]]*\)\{0,1\}$2:[[:space:]]*//p" "$1" | head -1; }
# The values files an Application takes from this repository ($values/<path>), as helm -f arguments, in order
app_values() { sed -n 's/^[[:space:]]*-[[:space:]]*\$values\//-f /p' "$1" | tr '\n' ' '; }

# fetch_chart <repo> <chart> <version>: the pinned chart into $OUT/charts, up to 3 attempts. GitHub's release-asset
# downloads (where these charts live) time out now and then; that turned CI red 5 times on 7 Dec (P15 F24). Only
# network/timeout errors are retried: a wrong version or chart name fails at once.
fetch_chart() {
    attempt=1
    while :; do
        if run_helm pull "$2" --repo "$1" --version "$3" -d "$OUT/charts" >"$OUT/charts/pull.log" 2>&1; then
            return 0
        fi
        if [ "$attempt" -ge 3 ] || ! grep -qiE 'deadline exceeded|timeout|timed out|connection (reset|refused)|EOF|TLS handshake|50[234]' "$OUT/charts/pull.log"; then
            cat "$OUT/charts/pull.log" >&2
            echo "fetch_chart: $2 $3 failed (attempt $attempt)" >&2
            return 1
        fi
        echo "   download of $2 $3 failed (attempt $attempt: $(head -c 120 "$OUT/charts/pull.log")...), retrying in $((attempt * 10)) s"
        sleep $((attempt * 10))
        attempt=$((attempt + 1))
    done
}

render() {
    rm -rf "$OUT" && mkdir -p "$OUT/rules" "$OUT/alertmanager" "$OUT/charts"
    echo "$CASES" | while IFS='|' read -r name namespace args; do
        echo "== $name: helm lint --strict + helm template"
        # shellcheck disable=SC2086 # $args is a list of arguments on purpose
        run_helm lint --strict "$CHART" $args --kube-version "$K8S_VERSION" >"$OUT/$name.lint.txt" 2>&1 \
            || { cat "$OUT/$name.lint.txt"; exit 1; }
        # shellcheck disable=SC2086
        run_helm template seatlock "$CHART" -n "$namespace" $args --kube-version "$K8S_VERSION" >"$OUT/$name.yaml"
        echo "   $(grep -c '^kind:' "$OUT/$name.yaml") objects"
    done

    # The platform charts as ArgoCD renders them: the pinned chart version, our values file, CRDs included
    # (AWS: the optional slim stack, argocd/aws/optional/monitoring.yaml, the same chart with one more values file)
    for f in argocd/apps/monitoring.yaml argocd/apps/loki.yaml argocd/apps/alloy.yaml argocd/aws/optional/monitoring.yaml \
             argocd/aws/apps/external-secrets.yaml; do
        app=$(basename "$f" .yaml); case "$f" in argocd/aws/*) app="$app-aws" ;; esac
        repo=$(app_field "$f" repoURL); chart=$(app_field "$f" chart); version=$(app_field "$f" targetRevision)
        release=$(app_field "$f" releaseName); values=$(app_values "$f")
        # The Application's destination namespace: the last `namespace:` in the file (the first is metadata's: argocd)
        ns=$(sed -n 's/^    namespace:[[:space:]]*//p' "$f" | tail -1)
        echo "== platform $app: $chart $version ($repo), values $values"
        [ -f "$OUT/charts/$chart-$version.tgz" ] || fetch_chart "$repo" "$chart" "$version"
        # shellcheck disable=SC2086 # $values is a list of -f arguments on purpose
        run_helm template "$release" "$OUT/charts/$chart-$version.tgz" -n "$ns" \
            $values --include-crds --kube-version "$K8S_VERSION" >"$OUT/platform-$app.yaml"
        echo "   $(grep -c '^kind:' "$OUT/platform-$app.yaml") objects"
    done

    # SeatLock's rules for promtool: the PrometheusRule's spec (everything under `spec:`, one indent level less)
    run_helm template seatlock "$CHART" -n seatlock-dev -f charts/seatlock/values-dev.yaml \
        --set monitoring.rules.enabled=true --show-only templates/monitoring/prometheusrule.yaml \
        --kube-version "$K8S_VERSION" | awk 'f {sub(/^  /, ""); print} /^spec:$/ {f=1}' >"$OUT/rules/seatlock.yaml"
    echo "== rules: $(grep -c 'alert:' "$OUT/rules/seatlock.yaml") alerts extracted"

    # The Alertmanager configuration kube-prometheus-stack renders into its Secret (base64), with the paths of the
    # mounted template and Slack token rewritten into this directory, for amtool
    awk '/^kind: Secret/ {s=1} /^---/ {s=0} s && /^  (alertmanager\.yaml|seatlock-slack\.tmpl):/ {print $1, $2}' \
        "$OUT/platform-monitoring.yaml" | while read -r key value; do
            printf '%s' "$value" | tr -d '"' | base64 -d >"$OUT/alertmanager/${key%:}"
        done
    [ -s "$OUT/alertmanager/alertmanager.yaml" ] || { echo "no Alertmanager configuration found in the render" >&2; exit 1; }
    mkdir -p "$OUT/alertmanager/secrets/alertmanager-slack"
    echo "placeholder-token" >"$OUT/alertmanager/secrets/alertmanager-slack/token"
    sed -e "s|/etc/alertmanager/config/|$OUT/alertmanager/|g" -e "s|/etc/alertmanager/secrets/|$OUT/alertmanager/secrets/|g" \
        "$OUT/alertmanager/alertmanager.yaml" >"$OUT/alertmanager/check.yaml"
    echo "== alertmanager: configuration extracted"
}

check() {
    [ -d "$OUT" ] || { echo "nothing rendered: run '$0 render' first" >&2; exit 1; }
    echo "== kubeconform -strict (Kubernetes $K8S_VERSION): rendered charts + ArgoCD manifests"
    # Skipped, with the reason: CustomResourceDefinition itself. Its schema is recursive (JSONSchemaProps), so the
    # pinned schema set has no standalone file for it. The only CRDs rendered here are the Prometheus Operator's
    # and External Secrets', shipped unchanged inside their pinned charts; the API server validates them on apply, and
    # every resource that USES them (ServiceMonitor, PrometheusRule, Prometheus, Alertmanager) is checked below.
    run_kubeconform -strict -summary -output text -kubernetes-version "$K8S_VERSION" \
        -schema-location "$K8S_SCHEMAS" -schema-location "$CRD_SCHEMAS" \
        -skip CustomResourceDefinition \
        "$OUT"/*.yaml argocd bootstrap/k3s platform/external-secrets/manifests
}

rules() {
    [ -s "$OUT/rules/seatlock.yaml" ] || { echo "no rules extracted: run '$0 render' first" >&2; exit 1; }
    echo "== promtool check rules"
    run_promtool "$OUT/rules" check rules seatlock.yaml
    echo "== promtool test rules"
    # shellcheck disable=SC2046 # one argument per test file on purpose
    run_promtool tests/rules test rules $(cd tests/rules && ls ./*.yaml)
}

alertmanager() {
    [ -s "$OUT/alertmanager/check.yaml" ] || { echo "no Alertmanager config extracted: run '$0 render' first" >&2; exit 1; }
    echo "== amtool check-config"
    run_amtool check-config "$OUT/alertmanager/check.yaml"
}

case "${1:-all}" in
    render) render ;;
    check) check ;;
    rules) rules ;;
    alertmanager) alertmanager ;;
    # Not `render && check && ...`: in a function called from an && list, sh ignores `set -e`, and a failing command
    # inside render would not stop the run
    all) render; check; rules; alertmanager ;;
    *) echo "usage: $0 [all|render|check|rules|alertmanager]" >&2; exit 2 ;;
esac
