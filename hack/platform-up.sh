#!/usr/bin/env bash
# Copyright 2026 The TLM Authors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Installs the TLM platform on a local kind cluster. Safe to rerun.
# Each step is one function; later milestones add a function and one line in main().
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-tlm}"
CALICO_VERSION="v3.33.1"
ENVOY_GATEWAY_VERSION="v1.10.1"
ENVOY_GATEWAY_CHART="oci://docker.io/envoyproxy/gateway-helm"
ENVOY_GATEWAY_NAMESPACE="envoy-gateway-system"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-300s}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTEXT="kind-${CLUSTER_NAME}"
CALICO_URL="https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/calico.yaml"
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
  command -v helm >/dev/null || die "helm is not on PATH"
  command -v docker >/dev/null || die "docker is not on PATH"
  docker info >/dev/null 2>&1 ||
    die "Docker is not reachable; log out and back in so your user is in the docker group"
  [[ -d "${ROOT}/config/crd/bases" ]] || die "config/crd/bases is missing; run 'make manifests'"
}

# A cluster created from an older deploy/kind/cluster.yaml lacks the host port mappings.
require_host_ports() {
  local ports port
  ports="$(docker port "${CLUSTER_NAME}-control-plane" 2>/dev/null || true)"
  for port in 30080 30443; do
    grep -q "^${port}/tcp -> " <<<"${ports}" ||
      die "kind cluster ${CLUSTER_NAME} does not publish node port ${port}; it predates deploy/kind/cluster.yaml. Run 'make platform-down' and retry"
  done
}

create_cluster() {
  if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
    log "kind cluster ${CLUSTER_NAME} exists; reusing it"
    require_host_ports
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

install_envoy_gateway() {
  log "installing Envoy Gateway ${ENVOY_GATEWAY_VERSION}"
  # The chart also installs the Gateway API and Envoy Gateway CRDs.
  helm --kube-context "${CONTEXT}" upgrade --install eg "${ENVOY_GATEWAY_CHART}" \
    --version "${ENVOY_GATEWAY_VERSION}" --namespace "${ENVOY_GATEWAY_NAMESPACE}" --create-namespace \
    --wait --timeout "${WAIT_TIMEOUT}"
  k -n "${ENVOY_GATEWAY_NAMESPACE}" wait --for=condition=Available deploy/envoy-gateway \
    --timeout="${WAIT_TIMEOUT}"
}

install_gateway() {
  log "installing GatewayClass and Gateway"
  k apply --server-side --force-conflicts -f "${ROOT}/deploy/platform/gateway/"
  k wait --for=condition=Accepted gatewayclass/tlm --timeout="${WAIT_TIMEOUT}"
  k -n "${ENVOY_GATEWAY_NAMESPACE}" wait --for=condition=Programmed gateway/tlm-gateway \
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
  install_envoy_gateway
  install_gateway
  install_crds
  log "running platform-check"
  CLUSTER_NAME="${CLUSTER_NAME}" "${ROOT}/hack/platform-check.sh"
}

main "$@"
