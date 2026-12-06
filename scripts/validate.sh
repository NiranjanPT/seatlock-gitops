#!/bin/sh
# Validates the seatlock chart and the ArgoCD manifests, offline from any cluster:
#   1. render: `helm lint --strict` and `helm template` for every values combination we deploy or will deploy
#   2. check:  kubeconform -strict on everything rendered, against the Kubernetes 1.37 schemas (and the CRD schemas
#              for ServiceMonitor and Application), both pinned to a commit so a check cannot change under us
#
#   scripts/validate.sh            # both steps (local: uses helm/kubeconform from PATH, else their pinned images)
#   scripts/validate.sh render     # step 1 only (CI: inside the helm image)
#   scripts/validate.sh check      # step 2 only (CI: inside the kubeconform image)
#
# POSIX sh on purpose: CI runs it inside the alpine-based helm and kubeconform images, which have no bash.
set -eu

cd "$(dirname "$0")/.."
CHART=charts/seatlock
OUT=build/validate
# The cluster's Kubernetes version (minikube v1.37.0; k3s gets the same minor in P16)
K8S_VERSION=1.37.0
HELM_IMAGE=alpine/helm:4.3.2@sha256:a3b9d617c0c30a6c488cebb429c4ba83995a26dc2184599af5fd408a361b2e67
KUBECONFORM_IMAGE=ghcr.io/yannh/kubeconform:v0.8.0-alpine@sha256:6b90a5f23d846140ce0194fe050b1995e546eba938f3a6bf10c039dd5e24588f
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

# name|helm arguments. values.yaml alone has no image tag (CI sets it per environment), so it gets a dummy one.
CASES='default|--set global.image.tag=0000000
dev|-f charts/seatlock/values-dev.yaml
aws|-f charts/seatlock/values-aws.yaml
dev-networkpolicy|-f charts/seatlock/values-dev.yaml --set networkPolicy.enabled=true --set networkPolicy.monitoringNamespace=monitoring --set networkPolicy.loadTestNamespace=seatlock-loadtest
dev-servicemonitor|-f charts/seatlock/values-dev.yaml --set serviceMonitor.enabled=true'

render() {
    rm -rf "$OUT" && mkdir -p "$OUT"
    echo "$CASES" | while IFS='|' read -r name args; do
        echo "== $name: helm lint --strict + helm template"
        # shellcheck disable=SC2086 # $args is a list of arguments on purpose
        run_helm lint --strict "$CHART" $args --kube-version "$K8S_VERSION" >"$OUT/$name.lint.txt" 2>&1 \
            || { cat "$OUT/$name.lint.txt"; exit 1; }
        # shellcheck disable=SC2086
        run_helm template seatlock "$CHART" -n seatlock-dev $args --kube-version "$K8S_VERSION" >"$OUT/$name.yaml"
        echo "   $(grep -c '^kind:' "$OUT/$name.yaml") objects"
    done
}

check() {
    [ -d "$OUT" ] || { echo "nothing rendered: run '$0 render' first" >&2; exit 1; }
    echo "== kubeconform -strict (Kubernetes $K8S_VERSION): rendered chart + ArgoCD manifests"
    run_kubeconform -strict -summary -output text -kubernetes-version "$K8S_VERSION" \
        -schema-location "$K8S_SCHEMAS" -schema-location "$CRD_SCHEMAS" \
        "$OUT"/*.yaml argocd
}

case "${1:-all}" in
    render) render ;;
    check) check ;;
    all) render && check ;;
    *) echo "usage: $0 [all|render|check]" >&2; exit 2 ;;
esac
