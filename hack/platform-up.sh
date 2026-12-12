#!/usr/bin/env bash
# Installs the TLM platform on a local kind cluster. Safe to rerun.
# Each step is one function; later milestones add a function and one line in main().
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-tlm}"
CALICO_VERSION="v3.33.1"
INGRESS_NGINX_VERSION="controller-v1.15.1"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-300s}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTEXT="kind-${CLUSTER_NAME}"
CALICO_URL="https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/calico.yaml"
INGRESS_NGINX_URL="https://raw.githubusercontent.com/kubernetes/ingress-nginx/${INGRESS_NGINX_VERSION}/deploy/static/provider/kind/deploy.yaml"
CRD_NAMES=(
  tenants.tlm.quantaspace.com
  extendednamespaces.tlm.quantaspace.com
  serviceblueprints.tlm.quantaspace.com
)

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
k() { kubectl --context "${CONTEXT}" "$@"; }

preflight() {
  command -v kind >/dev/null || die "kind is not on PATH"
  command -v kubectl >/dev/null || die "kubectl is not on PATH"
  command -v docker >/dev/null || die "docker is not on PATH"
  docker info >/dev/null 2>&1 ||
    die "Docker is not reachable; log out and back in so your user is in the docker group"
  [[ -d "${ROOT}/config/crd/bases" ]] || die "config/crd/bases is missing; run 'make manifests'"
}

create_cluster() {
  if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
    log "kind cluster ${CLUSTER_NAME} exists; reusing it"
    # Restores the kind-${CLUSTER_NAME} context if it was removed from kubeconfig.
    kind export kubeconfig --name "${CLUSTER_NAME}"
    return
  fi
  log "creating kind cluster ${CLUSTER_NAME}"
  kind create cluster --name "${CLUSTER_NAME}" --config "${ROOT}/deploy/kind/cluster.yaml"
}

install_calico() {
  log "installing Calico ${CALICO_VERSION}"
  # Server-side apply: Calico's CRDs exceed the client-side annotation size limit.
  k apply --server-side --force-conflicts -f "${CALICO_URL}"
  k -n kube-system rollout status ds/calico-node --timeout="${WAIT_TIMEOUT}"
  k -n kube-system rollout status deploy/calico-kube-controllers --timeout="${WAIT_TIMEOUT}"
  k wait --for=condition=Ready nodes --all --timeout="${WAIT_TIMEOUT}"
}

install_ingress_nginx() {
  log "installing ingress-nginx ${INGRESS_NGINX_VERSION}"
  k apply --server-side --force-conflicts -f "${INGRESS_NGINX_URL}"
  k -n ingress-nginx wait --for=condition=Available deploy/ingress-nginx-controller \
    --timeout="${WAIT_TIMEOUT}"
}

install_crds() {
  log "installing TLM CRDs"
  k apply --server-side --force-conflicts -f "${ROOT}/config/crd/bases/"
  local crds=("${CRD_NAMES[@]/#/crd/}")
  k wait --for=condition=Established "${crds[@]}" --timeout="${WAIT_TIMEOUT}"
}

main() {
  preflight
  create_cluster
  install_calico
  install_ingress_nginx
  install_crds
  log "running platform-check"
  CLUSTER_NAME="${CLUSTER_NAME}" "${ROOT}/hack/platform-check.sh"
}

main "$@"
