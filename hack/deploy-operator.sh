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
# When config/<name> renders a ValidatingWebhookConfiguration (the tenant operator),
# we return only once the API server reaches the webhooks: see wait_for_tenant_webhooks.
# When the live operator runs without leader election, we stop it before we apply: see stop_unelected_operator.
# Env: TLM_ROOT_DOMAIN, for tenant only: replaces the default rootDomain in its ConfigMap.
# For tenant, we also fill --gateway-address with the shared Envoy Service, which the onboarding smoke
# check dials: on kind, a tenant host resolves to 127.0.0.1 inside the pod.
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-tlm}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-300s}"
# Default host: on some hosts the Docker bridge resolver refuses Go's DNS queries, so "go mod download" fails on the bridge.
DOCKER_BUILD_NETWORK="${DOCKER_BUILD_NETWORK:-host}"
OPERATOR_NAMESPACE="tlm-system"
DEFAULT_ROOT_DOMAIN="127.0.0.1.nip.io"
CONFIG_HASH_ANNOTATION="tlm.quantaspace.com/config-hash"
# The tenant operator's webhook objects.
WEBHOOK_CONFIG="tlm-tenant-operator"
WEBHOOK_SERVICE="tlm-tenant-operator"
WEBHOOK_PORT="9443"
WEBHOOK_CERTIFICATES=(tlm-tenant-operator-ca tlm-tenant-operator-serving)
# The tenant operator's client identity for the onboarding hooks.
CLIENT_CERTIFICATE="tlm-tenant-operator-client"
GATEWAY_NAMESPACE="envoy-gateway-system"
GATEWAY_NAME="tlm-gateway"
GATEWAY_ADDRESS_ARG="- --gateway-address="
TENANT_WEBHOOK="vtenant.tlm.quantaspace.com"
BLUEPRINT_WEBHOOK="vserviceblueprint.tlm.quantaspace.com"
# The denials the probes below must get: an unknown feature and an unknown valueMapping reference.
TENANT_PROBE_DENIAL='spec.features[tlm-webhook-probe-unknown]: Invalid value: "tlm-webhook-probe-unknown": no ServiceBlueprint has this name'
BLUEPRINT_PROBE_DENIAL='spec.valueMapping[x]: Invalid value: "tenant.nope": unknown reference "tenant.nope"'

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTEXT="kind-${CLUSTER_NAME}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
k() { kubectl --context "${CONTEXT}" "$@"; }

usage() { die "usage: hack/deploy-operator.sh <name>"; }

# Prints the image ID of a reference, or nothing when it doesn't exist.
image_id() { docker image inspect "$1" --format '{{.Id}}' 2>/dev/null || true; }

# drop_superseded <old ID> <reference>: removes the image that a rebuild of the reference replaced, unless another tag
# still uses it. We remove only that ID, never every untagged image, because those may belong to other projects.
drop_superseded() {
  local old="$1" tags
  [[ -n "${old}" && "${old}" != "$(image_id "$2")" ]] || return 0
  tags="$(docker image inspect "${old}" --format '{{len .RepoTags}}' 2>/dev/null || echo 1)"
  [[ "${tags}" == 0 ]] || return 0
  docker image rm "${old}" >/dev/null 2>&1 || true
}

# Builds the dev image. Prints nothing; the build log goes to stderr.
# Build containers use ${DOCKER_BUILD_NETWORK}; nothing from the host is mounted.
# The compile stage takes gigabytes, so we tag it and delete the one that this build replaced. The current one stays:
# without it, an unchanged build compiles again.
build_image() {
  local repo="tlm-$1-operator" stage dev
  local args=(--network "${DOCKER_BUILD_NETWORK}" -f "${ROOT}/operators/$1/Dockerfile")
  stage="$(image_id "${repo}:build")"
  dev="$(image_id "${repo}:dev")"
  docker build "${args[@]}" --target builder -t "${repo}:build" "${ROOT}" >&2
  docker build "${args[@]}" -t "${repo}:dev" "${ROOT}" >&2
  drop_superseded "${stage}" "${repo}:build"
  drop_superseded "${dev}" "${repo}:dev"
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
      die "config/${name} has no '${object}'; the webhook wait expects these object names"
  done
}

# Prints the live Deployment's name and replicas, then one container argument per line. Prints nothing when it
# doesn't exist.
live_operator() {
  k -n "${OPERATOR_NAMESPACE}" get deploy "tlm-$1-operator" --ignore-not-found \
    -o 'jsonpath={.metadata.name} {.spec.replicas}{"\n"}{range .spec.template.spec.containers[*].args[*]}{@}{"\n"}{end}'
}

# True when live_operator's output is a Deployment that doesn't elect a leader.
runs_without_election() { [[ -n "$1" ]] && ! grep -qxF -- '--leader-elect=true' <<<"$1"; }

# No pod of the Deployment can still run the operator. pod-template-hash, with any value, keeps the pods of its older
# ReplicaSets in and pods that only carry the operator's label out. A Failed pod (evicted, for example) stays after a
# scale to 0, but its containers have ended.
no_operator_pods() {
  local pods
  pods="$(k -n "${OPERATOR_NAMESPACE}" get pods -l "app.kubernetes.io/name=tlm-$1-operator,pod-template-hash" \
    --field-selector=status.phase!=Failed,status.phase!=Succeeded -o name)" || return 1
  [[ -z "${pods}" ]] || { echo "still there: ${pods}"; return 1; }
}

# An operator without leader election ignores the Lease. The rolling update would start a pod that leads beside it,
# and both would write. So we scale it to 0 first and wait until its pods are gone. The apply puts the manifest's
# replicas back. When we exit before the apply succeeded, restore_replicas brings the operator back, and a rerun
# does the same again.
stop_unelected_operator() {
  local name="$1" live replicas
  live="$(live_operator "${name}")" || die "cannot read deploy/tlm-${name}-operator"
  runs_without_election "${live}" || return 0
  read -r _ replicas <<<"${live}"
  [[ "${replicas}" =~ ^[0-9]+$ ]] || die "cannot read the replicas of deploy/tlm-${name}-operator"
  log "tlm-${name}-operator runs without leader election; stopping its ${replicas} replica(s) before the new one starts"
  # shellcheck disable=SC2064  # the name and the count of this moment
  trap "restore_replicas '${name}' '${replicas}'" EXIT
  trap 'exit 130' INT TERM HUP   # so the EXIT trap runs
  k -n "${OPERATOR_NAMESPACE}" scale "deploy/tlm-${name}-operator" --replicas=0
  poll "tlm-${name}-operator still has pods" no_operator_pods "${name}"
}

# The EXIT trap from the scale to 0 until the apply succeeded. It is safe at any point in between: the Deployment is
# still the old version alone, or already the new one, which elects.
restore_replicas() {
  local deploy="deploy/tlm-$1-operator"
  trap '' INT TERM HUP   # a second Ctrl-C must not stop this
  printf 'ERROR: the new version was not applied; scaling %s back to %s replica(s)\n' "${deploy}" "$2" >&2
  if k -n "${OPERATOR_NAMESPACE}" scale "${deploy}" --replicas="$2" >&2; then
    printf 'ERROR: %s is back at %s replica(s); fix the cause and rerun hack/deploy-operator.sh %s\n' "${deploy}" "$2" "$1" >&2
  else
    printf 'ERROR: that failed too, so no operator runs. Run: kubectl --context %s -n %s scale %s --replicas=%s\n' \
      "${CONTEXT}" "${OPERATOR_NAMESPACE}" "${deploy}" "$2" >&2
  fi
}

apply_manifests() {
  k apply --server-side --force-conflicts -f - <<<"$1"
}

# An operator that reads its ConfigMap once at startup (the tenant operator) must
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

# The API server trusts the webhook's CA, reaches a ready pod and gets a full answer.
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
  stop_unelected_operator "${name}"
  apply_manifests "${rendered}" || die "cannot apply config/${name}"
  trap - EXIT INT TERM HUP   # the new version is in place: nothing to restore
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

# Sourcing the file defines the functions without deploying anything (hack/tenant-e2e.sh --self-test).
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
