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
CERT_MANAGER_VERSION="v1.21.3"
CERT_MANAGER_CHART="oci://quay.io/jetstack/charts/cert-manager"
PKI_NAMESPACE="platform-pki"
KPS_VERSION="96.2.1"
KPS_CHART="oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack"
TEMPO_VERSION="3.2.2"
TEMPO_CHART="oci://ghcr.io/grafana-community/helm-charts/tempo"
OTEL_COLLECTOR_VERSION="0.184.3"
OTEL_COLLECTOR_CHART="oci://ghcr.io/open-telemetry/opentelemetry-helm-charts/opentelemetry-collector"
OBSERVABILITY_NAMESPACE="platform-observability"
CNPG_VERSION="1.31.0"
CNPG_URL="https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v${CNPG_VERSION}/cnpg-${CNPG_VERSION}.yaml"
CNPG_NAMESPACE="cnpg-system"
PROMETHEUS_TARGET_QUERY='up{namespace="platform-observability",service="otel-collector"} == 1'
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
  command -v openssl >/dev/null || die "openssl is not on PATH"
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

install_pki() {
  log "installing cert-manager ${CERT_MANAGER_VERSION} and the platform-ca issuer"
  helm --kube-context "${CONTEXT}" upgrade --install cert-manager "${CERT_MANAGER_CHART}" \
    --version "${CERT_MANAGER_VERSION}" --namespace "${PKI_NAMESPACE}" --create-namespace \
    -f "${ROOT}/deploy/platform/pki/cert-manager-values.yaml" \
    --wait --timeout "${WAIT_TIMEOUT}"
  # By file name: the directory also holds a values file, which is not a manifest.
  k apply --server-side --force-conflicts -f "${ROOT}/deploy/platform/pki/platform-ca.yaml"
  k -n "${PKI_NAMESPACE}" wait --for=condition=Ready certificate/platform-root-ca \
    --timeout="${WAIT_TIMEOUT}"
  k wait --for=condition=Ready clusterissuer/platform-ca --timeout="${WAIT_TIMEOUT}"
}

install_gateway() {
  log "installing GatewayClass, Gateway and the wildcard certificate"
  k apply --server-side --force-conflicts -f "${ROOT}/deploy/platform/gateway/"
  k -n "${ENVOY_GATEWAY_NAMESPACE}" wait --for=condition=Ready certificate/tlm-gateway-wildcard \
    --timeout="${WAIT_TIMEOUT}"
  k wait --for=condition=Accepted gatewayclass/tlm --timeout="${WAIT_TIMEOUT}"
  k -n "${ENVOY_GATEWAY_NAMESPACE}" wait --for=condition=Programmed gateway/tlm-gateway \
    --timeout="${WAIT_TIMEOUT}"
}

# Runs the Prometheus target query through the API server's service proxy. Prints the response body.
query_collector_target() {
  local q
  q="$(printf '%s' "${PROMETHEUS_TARGET_QUERY}" | sed -e 's/%/%25/g' -e 's/{/%7B/g' -e 's/}/%7D/g' -e 's/"/%22/g' -e 's/=/%3D/g' -e 's/ /%20/g')"
  k get --raw "/api/v1/namespaces/${OBSERVABILITY_NAMESPACE}/services/kps-prometheus:9090/proxy/api/v1/query?query=${q}"
}

# True when the response is a success with a non-empty result.
collector_target_is_up() {
  local body="$1"
  grep -q '"status":"success"' <<<"${body}" && ! grep -q '"result":\[\]' <<<"${body}"
}

wait_for_collector_target() {
  log "waiting for Prometheus to scrape the Collector"
  local deadline=$((SECONDS + ${WAIT_TIMEOUT%s})) body
  until body="$(query_collector_target 2>/dev/null)" && collector_target_is_up "${body}"; do
    ((SECONDS < deadline)) || die "Prometheus target otel-collector is not up after ${WAIT_TIMEOUT}"
    sleep 5
  done
}

# Installs one observability release: name, chart, version, values file.
helm_observability() {
  helm --kube-context "${CONTEXT}" upgrade --install "$1" "$2" --version "$3" \
    --namespace "${OBSERVABILITY_NAMESPACE}" --create-namespace \
    -f "${ROOT}/deploy/platform/observability/$4" --wait --timeout "${WAIT_TIMEOUT}"
}

# Creates the Grafana admin Secret once. A rerun keeps it, so the password never changes and
# Grafana never restarts. The password goes through a pipe, never an argument or a log.
ensure_grafana_admin_secret() {
  if k -n "${OBSERVABILITY_NAMESPACE}" get secret kps-grafana-admin >/dev/null 2>&1; then
    return
  fi
  local password
  password="$(openssl rand -hex 24)" || die "openssl failed to generate the Grafana admin password"
  [[ -n "${password}" ]] || die "openssl produced an empty Grafana admin password"
  k get namespace "${OBSERVABILITY_NAMESPACE}" >/dev/null 2>&1 || k create namespace "${OBSERVABILITY_NAMESPACE}"
  printf '%s' "${password}" | k -n "${OBSERVABILITY_NAMESPACE}" create secret generic kps-grafana-admin \
    --from-literal=admin-user=admin \
    --from-file=admin-password=/dev/stdin
}

install_observability() {
  ensure_grafana_admin_secret
  log "installing kube-prometheus-stack ${KPS_VERSION}, Tempo ${TEMPO_VERSION}, OpenTelemetry Collector ${OTEL_COLLECTOR_VERSION}"
  helm_observability kps "${KPS_CHART}" "${KPS_VERSION}" kube-prometheus-stack-values.yaml
  # Tempo before the Collector, so the exporter's first connection succeeds.
  helm_observability tempo "${TEMPO_CHART}" "${TEMPO_VERSION}" tempo-values.yaml
  helm_observability otel-collector "${OTEL_COLLECTOR_CHART}" "${OTEL_COLLECTOR_VERSION}" opentelemetry-collector-values.yaml
  # helm --wait does not cover the Prometheus StatefulSet: the operator creates it after Helm returns.
  k -n "${OBSERVABILITY_NAMESPACE}" wait --for=condition=Available prometheus/kps-prometheus \
    --timeout="${WAIT_TIMEOUT}"
  wait_for_collector_target
}

install_crds() {
  log "installing TLM CRDs"
  k apply --server-side --force-conflicts -f "${ROOT}/config/crd/bases/"
  local crds=("${CRD_NAMES[@]/#/crd/}")
  k wait --for=condition=Established "${crds[@]}" --timeout="${WAIT_TIMEOUT}"
}

# CloudNativePG is platform infrastructure: the data-store operators of an app create its Clusters.
install_cnpg() {
  log "installing CloudNativePG ${CNPG_VERSION}"
  # Server-side apply: the CRDs exceed the client-side annotation size limit.
  k apply --server-side --force-conflicts -f "${CNPG_URL}"
  k -n "${CNPG_NAMESPACE}" wait --for=condition=Available deploy/cnpg-controller-manager \
    --timeout="${WAIT_TIMEOUT}"
  k wait --for=condition=Established crd/clusters.postgresql.cnpg.io crd/databases.postgresql.cnpg.io \
    --timeout="${WAIT_TIMEOUT}"
  # Needs the PodMonitor CRD from kube-prometheus-stack, which install_observability has installed.
  k apply --server-side --force-conflicts -f "${ROOT}/deploy/platform/observability/cnpg-podmonitor.yaml"
}

# Installs CloudNativePG, then builds the operator images, loads them into kind and applies config/<name>.
install_operators() {
  install_cnpg
  log "installing the TLM operators"
  "${ROOT}/hack/deploy-operator.sh" extended-namespace
}

main() {
  preflight
  create_cluster
  install_calico
  install_envoy_gateway
  install_pki
  install_gateway
  install_observability
  install_crds
  install_operators
  log "running platform-check"
  CLUSTER_NAME="${CLUSTER_NAME}" "${ROOT}/hack/platform-check.sh"
}

main "$@"
