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

# Read-only platform readiness check. Prints PASS or FAIL per check and exits 1 if any FAIL.
# To add a check, write a check_* function that returns non-zero with a reason on stdout,
# and add one run_check line in main().
set -uo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-tlm}"
CONTEXT="kind-${CLUSTER_NAME}"
CRD_NAMES=(
  tenants.tlm.quantaspace.com
  extendednamespaces.tlm.quantaspace.com
  serviceblueprints.tlm.quantaspace.com
)
GATEWAY_NAMESPACE="envoy-gateway-system"
CHECK_URL="http://check.127.0.0.1.nip.io/"
FAILED=0

k() { kubectl --context "${CONTEXT}" --request-timeout=20s "$@"; }

run_check() {
  local name="$1" reason
  shift
  if reason="$("$@" 2>&1)"; then
    printf 'PASS %s\n' "${name}"
  else
    printf 'FAIL %s: %s\n' "${name}" "${reason//$'\n'/ }"
    FAILED=1
  fi
}

# Runs kubectl and keeps stderr in the output so a FAIL carries the reason.
jsonpath() { k "$@" 2>&1; }

check_nodes_ready() {
  local out
  out="$(jsonpath get nodes -o 'jsonpath={range .items[*]}{.metadata.name}={.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}')" || { echo "${out}"; return 1; }
  [[ -n "${out}" ]] || { echo "no nodes found"; return 1; }
  local bad
  # grep -v exits 1 when every node is Ready (no lines to print); that is success here, not an error.
  bad="$(grep -v '=True$' <<<"${out}" || true)"
  [[ -z "${bad}" ]] || { echo "not Ready: ${bad}"; return 1; }
}

check_daemonset_ready() {
  local ns="$1" name="$2" out desired ready
  out="$(jsonpath -n "${ns}" get "ds/${name}" -o 'jsonpath={.status.desiredNumberScheduled} {.status.numberReady}')" || { echo "${out}"; return 1; }
  read -r desired ready <<<"${out}"
  [[ "${desired:-0}" -gt 0 && "${desired}" == "${ready:-0}" ]] ||
    { echo "ds/${name} ready ${ready:-0}/${desired:-0}"; return 1; }
}

check_deployment_available() {
  local ns="$1" name="$2" out
  out="$(jsonpath -n "${ns}" get "deploy/${name}" -o 'jsonpath={.status.conditions[?(@.type=="Available")].status}')" || { echo "${out}"; return 1; }
  [[ "${out}" == "True" ]] || { echo "deploy/${name} Available=${out:-unknown}"; return 1; }
}

check_crd_established() {
  local name="$1" out
  out="$(jsonpath get "crd/${name}" -o 'jsonpath={.status.conditions[?(@.type=="Established")].status}')" || { echo "${out}"; return 1; }
  [[ "${out}" == "True" ]] || { echo "Established=${out:-unknown}"; return 1; }
}

check_gateway_condition() {
  local kind="$1" type="$2" ns="${3:-}" out
  local args=(get "${kind}")
  [[ -z "${ns}" ]] || args=(-n "${ns}" "${args[@]}")
  out="$(jsonpath "${args[@]}" -o "jsonpath={.status.conditions[?(@.type==\"${type}\")].status}")" || { echo "${out}"; return 1; }
  [[ "${out}" == "True" ]] || { echo "${kind} ${type}=${out:-unknown}"; return 1; }
}

# Envoy answers 404 when no route matches, which proves traffic reaches it from the host.
# --resolve avoids depending on nip.io DNS; the URL and Host header stay the same.
check_gateway_http_404() {
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    --resolve check.127.0.0.1.nip.io:80:127.0.0.1 "${CHECK_URL}" 2>&1)" || { echo "${code}"; return 1; }
  [[ "${code}" == "404" ]] || { echo "GET ${CHECK_URL} returned ${code}, want 404"; return 1; }
}

main() {
  run_check "node Ready" check_nodes_ready
  run_check "calico-node ready" check_daemonset_ready kube-system calico-node
  run_check "calico-kube-controllers available" check_deployment_available kube-system calico-kube-controllers
  run_check "envoy-gateway available" check_deployment_available "${GATEWAY_NAMESPACE}" envoy-gateway
  run_check "GatewayClass tlm accepted" check_gateway_condition gatewayclass/tlm Accepted
  run_check "Gateway tlm-gateway programmed" check_gateway_condition gateway/tlm-gateway Programmed "${GATEWAY_NAMESPACE}"
  run_check "HTTP ${CHECK_URL} returns 404" check_gateway_http_404
  local crd
  for crd in "${CRD_NAMES[@]}"; do
    run_check "CRD ${crd} established" check_crd_established "${crd}"
  done
  if [[ "${FAILED}" -ne 0 ]]; then
    echo "platform-check: FAILED"
    exit 1
  fi
  echo "platform-check: all checks passed"
}

main "$@"
