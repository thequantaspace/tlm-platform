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

# Builds operator <name>, loads the image into the kind cluster and applies config/<name>.
# Usage: hack/deploy-operator.sh <name>      (extended-namespace or tenant)
# The image tag is the first 12 hex digits of the image ID, so an unchanged build deploys
# nothing new. Safe to rerun.
# When config/<name> renders a ValidatingWebhookConfiguration (the tenant operator, milestone 7),
# we return only once the API server reaches the webhooks: see wait_for_tenant_webhooks.
# Env: TLM_ROOT_DOMAIN, for tenant only: replaces the default rootDomain in its ConfigMap.
# For tenant, we also fill --gateway-address with the shared Envoy Service, which the onboarding smoke
# check dials (milestone 8 brief section 3.5): on kind, a tenant host resolves to 127.0.0.1 inside the pod.
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-tlm}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-300s}"
# Default host: the Docker bridge resolver on this VM refuses Go's DNS queries, so "go mod download" fails on the bridge.
DOCKER_BUILD_NETWORK="${DOCKER_BUILD_NETWORK:-host}"
OPERATOR_NAMESPACE="tlm-system"
DEFAULT_ROOT_DOMAIN="127.0.0.1.nip.io"
CONFIG_HASH_ANNOTATION="tlm.quantaspace.com/config-hash"
# The tenant operator's webhook objects (milestone 7 brief, sections 1.2 and 2.1).
WEBHOOK_CONFIG="tlm-tenant-operator"
WEBHOOK_SERVICE="tlm-tenant-operator"
WEBHOOK_PORT="9443"
WEBHOOK_CERTIFICATES=(tlm-tenant-operator-ca tlm-tenant-operator-serving)
# The tenant operator's client identity for the onboarding hooks (milestone 8 brief section 3.1).
CLIENT_CERTIFICATE="tlm-tenant-operator-client"
GATEWAY_NAMESPACE="envoy-gateway-system"
GATEWAY_NAME="tlm-gateway"
GATEWAY_ADDRESS_ARG="- --gateway-address="
TENANT_WEBHOOK="vtenant.tlm.quantaspace.com"
BLUEPRINT_WEBHOOK="vserviceblueprint.tlm.quantaspace.com"
# The denials the probes below must get: brief section 4 T-feature-unknown and section 5.3 B-vm-ref.
TENANT_PROBE_DENIAL='spec.features[tlm-webhook-probe-unknown]: Invalid value: "tlm-webhook-probe-unknown": no ServiceBlueprint has this name'
BLUEPRINT_PROBE_DENIAL='spec.valueMapping[x]: Invalid value: "tenant.nope": unknown reference "tenant.nope"'

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTEXT="kind-${CLUSTER_NAME}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
k() { kubectl --context "${CONTEXT}" "$@"; }

usage() { die "usage: hack/deploy-operator.sh <name>"; }

# Builds the dev image. Prints nothing; the build log goes to stderr.
# Build containers use ${DOCKER_BUILD_NETWORK}; nothing from the host is mounted.
build_image() {
  local name="$1"
  docker build --network "${DOCKER_BUILD_NETWORK}" -f "${ROOT}/operators/${name}/Dockerfile" -t "tlm-${name}-operator:dev" "${ROOT}" >&2
}

# Prints the first 12 hex digits of the dev image's ID as the content tag. The image ID is a hash
# of the build output, so an unchanged build keeps its tag.
content_tag() {
  local name="$1" id
  id="$(docker image inspect "tlm-${name}-operator:dev" --format '{{.Id}}')"
  id="${id#sha256:}"
  printf 'tlm-%s-operator:%s' "${name}" "${id:0:12}"
}

# True when every kind node already has the image.
image_on_all_nodes() {
  local image="$1" node
  local nodes
  # "kind get nodes" exits 0 with no output for a cluster that does not exist, so we check for that.
  nodes="$(kind get nodes --name "${CLUSTER_NAME}")"
  [[ -n "${nodes}" ]] || die "kind cluster '${CLUSTER_NAME}' has no nodes; check CLUSTER_NAME and that the cluster is up"
  while read -r node; do
    docker exec "${node}" crictl inspecti "docker.io/library/${image}" >/dev/null 2>&1 || return 1
  done <<<"${nodes}"
}

# Tags the dev image with the content tag and loads it into kind. A rerun with an unchanged image
# does nothing. The normal path is a plain "kind load". The legacy docker builder with the
# containerd image store leaves layer blobs out of "docker save", which can still exit 0, so a
# load only counts when the image is on every node afterwards. Otherwise we fall back to a
# flattened copy (docker export | docker import) that saves cleanly; it keeps the user and
# entrypoint but drops Env, WorkingDir and labels.
load_image() {
  local name="$1" image="$2" container platform
  if image_on_all_nodes "${image}"; then
    log "${image} is already on every kind node"
    return
  fi
  docker tag "tlm-${name}-operator:dev" "${image}"
  if kind load docker-image "${image}" --name "${CLUSTER_NAME}" && image_on_all_nodes "${image}"; then
    return
  fi
  log "kind load did not leave ${image} on every node (docker save of this build lacks layer blobs); flattening the image and loading that instead"
  platform="$(docker image inspect "tlm-${name}-operator:dev" --format '{{.Os}}/{{.Architecture}}')"
  container="$(docker create "tlm-${name}-operator:dev")"
  docker export "${container}" |
    docker import --platform "${platform}" \
      --change 'USER 65532:65532' --change 'ENTRYPOINT ["/manager"]' - "${image}" >/dev/null
  docker rm "${container}" >/dev/null
  kind load docker-image "${image}" --name "${CLUSTER_NAME}"
  image_on_all_nodes "${image}" || die "${image} is not on every kind node after the flattened load"
}

# The tenant operator's ConfigMap holds rootDomain. We match the literal default line the same
# way we match the image line, so a renamed key fails loudly instead of being skipped.
render_root_domain() {
  local name="$1" rendered="$2" line="rootDomain: \"${DEFAULT_ROOT_DOMAIN}\""
  if [[ "${name}" != tenant || -z "${TLM_ROOT_DOMAIN:-}" ]]; then
    printf '%s\n' "${rendered}"
    return
  fi
  [[ "${TLM_ROOT_DOMAIN}" =~ ^[a-z0-9.-]+$ ]] || die "TLM_ROOT_DOMAIN '${TLM_ROOT_DOMAIN}' is not a lowercase DNS name"
  grep -qF "${line}" <<<"${rendered}" || die "config/${name} has no '${line}' to replace"
  sed "s|${line//./\\.}|rootDomain: \"${TLM_ROOT_DOMAIN}\"|" <<<"${rendered}"
}

# The Envoy Service's name is generated, so we find it by the labels Envoy Gateway puts on it.
gateway_address() {
  local services
  services="$(k -n "${GATEWAY_NAMESPACE}" get svc \
    -l "gateway.envoyproxy.io/owning-gateway-name=${GATEWAY_NAME},gateway.envoyproxy.io/owning-gateway-namespace=${GATEWAY_NAMESPACE}" \
    -o 'jsonpath={.items[*].metadata.name}')" || die "cannot list the Envoy Services in ${GATEWAY_NAMESPACE}"
  [[ -n "${services}" && "${services}" != *" "* ]] ||
    die "want exactly one Envoy Service for gateway ${GATEWAY_NAMESPACE}/${GATEWAY_NAME}, found '${services}'"
  printf '%s.%s.svc:443' "${services}" "${GATEWAY_NAMESPACE}"
}

# The tenant manager carries the placeholder arg '--gateway-address=' with no value. We match it
# exactly, so a renamed flag fails loudly instead of being skipped.
render_gateway_address() {
  local name="$1" rendered="$2" address
  if [[ "${name}" != tenant ]]; then
    printf '%s\n' "${rendered}"
    return
  fi
  grep -qE -- "^ *${GATEWAY_ADDRESS_ARG}\$" <<<"${rendered}" || die "config/${name} has no empty '${GATEWAY_ADDRESS_ARG#- }' to fill"
  address="$(gateway_address)"
  sed -E "s|^( *)${GATEWAY_ADDRESS_ARG}\$|\1${GATEWAY_ADDRESS_ARG}${address}|" <<<"${rendered}"
}

# Prints config/<name> as we apply it: the content-tagged image and, for tenant, the root domain
# and the gateway address.
render_manifests() {
  local name="$1" image="$2" rendered
  rendered="$(kubectl kustomize "${ROOT}/config/${name}")"
  grep -q "image: tlm-${name}-operator:dev" <<<"${rendered}" ||
    die "config/${name} has no image tlm-${name}-operator:dev to replace"
  rendered="$(render_root_domain "${name}" "${rendered}")"
  rendered="$(render_gateway_address "${name}" "${rendered}")"
  sed "s|image: tlm-${name}-operator:dev|image: ${image}|" <<<"${rendered}"
}

has_webhook_configuration() { grep -q '^kind: ValidatingWebhookConfiguration$' <<<"$1"; }

# The cainjector owns caBundle. A rendered caBundle would make our forced apply take the field over
# and blank it on every rerun, which under failurePolicy Fail refuses every Tenant write.
check_webhook_manifests() {
  local name="$1" rendered="$2" object
  has_webhook_configuration "${rendered}" || return 0
  [[ "${name}" == tenant ]] ||
    die "config/${name} renders a ValidatingWebhookConfiguration, but only the tenant operator's webhooks have a readiness wait"
  ! grep -q 'caBundle:' <<<"${rendered}" || die "config/${name} renders a caBundle; leave it to the cert-manager cainjector"
  for object in "name: ${WEBHOOK_CONFIG}" "name: ${TENANT_WEBHOOK}" "name: ${BLUEPRINT_WEBHOOK}" \
    "cert-manager.io/inject-ca-from: ${OPERATOR_NAMESPACE}/tlm-tenant-operator-serving" \
    "${WEBHOOK_CERTIFICATES[@]/#/name: }"; do
    grep -qF "${object}" <<<"${rendered}" ||
      die "config/${name} has no '${object}'; the webhook wait expects the milestone 7 names"
  done
}

apply_manifests() {
  k apply --server-side --force-conflicts -f - <<<"$1"
}

# An operator that reads its ConfigMap once at startup (the tenant operator, decision 6) must
# restart when the ConfigMap changes. We stamp a hash of the applied data on the pod template:
# an unchanged ConfigMap patches the same value, which rolls nothing.
roll_on_config_change() {
  local name="$1" data hash
  k -n "${OPERATOR_NAMESPACE}" get configmap "tlm-${name}-operator" >/dev/null 2>&1 || return 0
  data="$(k -n "${OPERATOR_NAMESPACE}" get configmap "tlm-${name}-operator" -o 'jsonpath={.data}')"
  hash="$(sha256sum <<<"${data}")"
  hash="${hash:0:16}"
  k -n "${OPERATOR_NAMESPACE}" patch "deploy/tlm-${name}-operator" --type merge \
    -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"${CONFIG_HASH_ANNOTATION}\":\"${hash}\"}}}}}"
}

# Polls a check function until it succeeds or WAIT_TIMEOUT passes. The function prints its
# reason on failure; we show the last one in the error.
poll() {
  local what="$1" deadline=$((SECONDS + ${WAIT_TIMEOUT%s})) reason
  shift
  until reason="$("$@" 2>&1)"; do
    ((SECONDS < deadline)) || die "${what} after ${WAIT_TIMEOUT}: ${reason//$'\n'/ }"
    sleep 3
  done
}

# Every webhook in the configuration has a caBundle. We never print the bundle itself.
webhook_ca_bundles_set() {
  local out names=() line
  out="$(k get "validatingwebhookconfiguration/${WEBHOOK_CONFIG}" \
    -o 'jsonpath={range .webhooks[*]}{.name} {.clientConfig.caBundle}{"\n"}{end}')" || return 1
  while read -r line; do
    [[ -n "${line}" ]] || continue
    [[ "${line}" == *" "?* ]] || { echo "webhook ${line% *} has an empty caBundle"; return 1; }
    names+=("${line%% *}")
  done <<<"${out}"
  [[ " ${names[*]} " == *" ${TENANT_WEBHOOK} "* && " ${names[*]} " == *" ${BLUEPRINT_WEBHOOK} "* ]] ||
    { echo "webhooks '${names[*]}', want ${TENANT_WEBHOOK} and ${BLUEPRINT_WEBHOOK}"; return 1; }
}

# An EndpointSlice of the Service lists the webhook port and at least one ready address.
webhook_endpoints_ready() {
  local out
  out="$(k -n "${OPERATOR_NAMESPACE}" get endpointslices -l "kubernetes.io/service-name=${WEBHOOK_SERVICE}" \
    -o 'jsonpath={range .items[*]}{.ports[*].port}|{.endpoints[*].conditions.ready}{"\n"}{end}')" || return 1
  grep -qE "(^| )${WEBHOOK_PORT}( [^|]*)?\|.*true" <<<"${out}" ||
    { echo "Service ${WEBHOOK_SERVICE} has no ready endpoint on port ${WEBHOOK_PORT}"; return 1; }
}

# A Tenant whose only fault is an unknown feature key: only the webhook denies it.
denied_tenant_probe() {
  cat <<'YAML'
apiVersion: tlm.quantaspace.com/v1alpha1
kind: Tenant
metadata:
  name: tlm-webhook-probe
spec:
  displayName: Webhook probe
  subdomain: tlm-webhook-probe
  admin:
    firstName: Webhook
    lastName: Probe
    email: probe@webhook-probe.test
  features:
    tlm-webhook-probe-unknown:
      enabled: false
YAML
}

# The same Tenant without the fault: the webhook must admit it, so it answers from a full cache.
admitted_tenant_probe() { denied_tenant_probe | sed '/^  features:$/,$d'; }

# A ServiceBlueprint whose only fault is a valueMapping reference the grammar refuses.
denied_blueprint_probe() {
  cat <<'YAML'
apiVersion: tlm.quantaspace.com/v1alpha1
kind: ServiceBlueprint
metadata:
  name: webhook-probe
spec:
  target:
    apiVersion: tlm.quantaspace.com/v1alpha1
    kind: WebhookProbe
  eligibility:
    plans: [free]
  defaultEnablement: optIn
  valueMapping:
    x: tenant.nope
  readiness:
    condition: Ready
YAML
}

# Server dry-runs persist nothing. The webhook answers a field error with reason Invalid, and
# kubectl prints that as 'The <Kind> "<name>" is invalid: <field>: <message>', without the webhook's
# name. So we match the field and the rule's own message, which only the webhook's Go code produces:
# no CRD rule can see the catalog or parse a valueMapping reference.
probe_denied() {
  local probe="$1" expected="$2" out
  if out="$("${probe}" | k create --dry-run=server -o name -f - 2>&1)"; then
    echo "${probe} was admitted: ${out}"
    return 1
  fi
  [[ "${out}" == *"${expected}"* ]] || { echo "${probe}: ${out}"; return 1; }
}

probe_admitted() {
  local out
  out="$(admitted_tenant_probe | k create --dry-run=server -o name -f - 2>&1)" ||
    { echo "admitted_tenant_probe was refused: ${out}"; return 1; }
}

webhooks_answer() {
  probe_denied denied_tenant_probe "${TENANT_PROBE_DENIAL}" &&
    probe_denied denied_blueprint_probe "${BLUEPRINT_PROBE_DENIAL}" &&
    probe_admitted
}

# The API server trusts the webhook's CA, reaches a ready pod and gets a full answer (brief 2.2).
# Tenant and ServiceBlueprint writes wait on this; nothing before it writes either kind.
wait_for_tenant_webhooks() {
  log "waiting for the tenant operator's webhooks"
  local certs=("${WEBHOOK_CERTIFICATES[@]/#/certificate/}")
  k -n "${OPERATOR_NAMESPACE}" wait --for=condition=Ready "${certs[@]}" --timeout="${WAIT_TIMEOUT}" ||
    die "webhook Certificates ${WEBHOOK_CERTIFICATES[*]} are not Ready after ${WAIT_TIMEOUT}; see 'kubectl -n ${OPERATOR_NAMESPACE} describe certificate'"
  poll "the cainjector has not filled the caBundle of validatingwebhookconfiguration/${WEBHOOK_CONFIG}" webhook_ca_bundles_set
  poll "Service ${OPERATOR_NAMESPACE}/${WEBHOOK_SERVICE} has no ready endpoint" webhook_endpoints_ready
  poll "the webhooks do not answer server dry-runs as expected" webhooks_answer
  log "webhooks ${TENANT_WEBHOOK} and ${BLUEPRINT_WEBHOOK} answer"
}

main() {
  [[ $# -eq 1 ]] || usage
  local name="$1" image rendered
  [[ -f "${ROOT}/operators/${name}/Dockerfile" ]] || die "operators/${name}/Dockerfile not found"
  [[ -d "${ROOT}/config/${name}" ]] || die "config/${name} not found"
  log "building tlm-${name}-operator"
  build_image "${name}"
  image="$(content_tag "${name}")"
  rendered="$(render_manifests "${name}" "${image}")"
  check_webhook_manifests "${name}" "${rendered}"
  log "loading ${image} into kind cluster ${CLUSTER_NAME}"
  load_image "${name}" "${image}"
  log "applying config/${name}"
  apply_manifests "${rendered}"
  roll_on_config_change "${name}"
  if [[ "${name}" == tenant ]]; then
    # The kubelet can't start the pod until the client certificate's Secret exists.
    k -n "${OPERATOR_NAMESPACE}" wait --for=condition=Ready "certificate/${CLIENT_CERTIFICATE}" --timeout="${WAIT_TIMEOUT}" ||
      die "Certificate ${OPERATOR_NAMESPACE}/${CLIENT_CERTIFICATE} is not Ready after ${WAIT_TIMEOUT}"
  fi
  k -n "${OPERATOR_NAMESPACE}" rollout status "deploy/tlm-${name}-operator" --timeout="${WAIT_TIMEOUT}"
  if has_webhook_configuration "${rendered}"; then
    wait_for_tenant_webhooks
  fi
}

main "$@"
