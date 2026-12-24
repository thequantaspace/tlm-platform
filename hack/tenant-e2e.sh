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

# End-to-end run of TLM on the kind cluster: the tenant reconciler, its admission webhooks, the admin bootstrap
# and its hardening, the deletion cleanup behind the finalizer, and the onboarding of a new app service with no
# TLM change. Every check is labelled "<group> <n>", and its PASS or FAIL line carries that label.
#
# Usage: hack/tenant-e2e.sh [group ...]     or     hack/tenant-e2e.sh --self-test (offline helper tests)
#   Groups, run in this order when none is given:
#     contract provision state traffic mtls observability idempotency isolation plan catalog drift
#     testblueprints deletion                       (this file: evidence 40 to 54)
#     webhooks conflict                             (hack/e2e/webhooks.sh: evidence 55 to 67)
#     bootstrap                                     (hack/e2e/bootstrap.sh: evidence 70 to 88)
#     hardening                                     (hack/e2e/hardening.sh: evidence 89-h*)
#   hardening:<step,...> runs only those of h1 (notification dedupe, Redis down), h2 (invitationSentAt, operator
#   restart, activation) and h3 (localdomain DNS, welcome send latency); its setup (h0) and teardown (h9) always run.
#     finalizer                                     (hack/e2e/finalizer.sh: evidence 40-finalizer-* to 49-*)
#   finalizer:<step,...> runs only those of f1 (deletion timeline), f2 (Helm and CNPG teardown logs), f3 (a stuck
#   child), f4 (operator restart mid-deletion), f5 (host hand-over) and f6 (metrics, dashboard); f0 and f9 always run.
#     failover                                      (hack/e2e/failover.sh: evidence 68-failover-*)
#     search                                        (hack/e2e/search.sh: evidence 40-search-* to 47-*)
#   search:<step,...> runs only those of s1 (before registration), s2 (registration), s3 (per-tenant control,
#   subscription), s7 (the app: sign-in, channels, messages, websocket, video, search, isolation; evidence 74 to 76
#   and 79), s6 (metrics, dashboard), s4 (deletion) and s5 (unregistration); s0 and s9 always run.
#   bootstrap:<step,...> runs only those bootstrap steps, named by evidence number (bootstrap:74,83), plus
#   the steps they need: 70 and 72 always (the clean slate and the fixture Tenants), 73 for the setup links,
#   and the steps whose Tenants or counters a later step reads (bs_select_steps). 82, 87 and the summary always run.
#   Each group writes its evidence files into the evidence directory, and the run ends with
#   69-e2e-summary.txt, a PASS/FAIL tally. Every command we run is recorded on a line that starts with "$ ".
#   In those lines "k" means "kubectl --context <context>".
#
# Environment:
#   CLUSTER_NAME (tlm), KUBE_CONTEXT (kind-$CLUSTER_NAME), NEXUS_DIR (../nexus), TLM_ROOT_DOMAIN (127.0.0.1.nip.io)
#   E2E_QUIET_SECONDS (300)          idempotency 60 quiet period; shorten it for a dry run
#   E2E_RESTART_SETTLE_SECONDS (60)  how long we watch for writes after an operator restart (idempotency 61)
#   E2E_READY_TIMEOUT (900)          the longest we wait for a Tenant to become Ready
#   E2E_ORDER_SLACK_SECONDS (0)      tolerated seconds by which a child may precede its dependency's
#                                    ServiceReady lastTransitionTime (provision 23); 0 is the strict criterion
#   E2E_GATEWAY_SERVICE_NAME (tlm-gateway)  the service.name Envoy puts on its spans (observability 53)
#   E2E_EVIDENCE_DIR (.verification/e2e)  where the evidence files go
#   bootstrap only: E2E_PRODUCT_NAME (Nexus), E2E_SETUP_LINK_FORM (query, or fragment),
#   E2E_ACTIVATION_SECONDS (60), E2E_RECONCILE_SETTLE_SECONDS (20), E2E_POLL_FLAT_SECONDS (90),
#   E2E_BOOTSTRAP_TIMEOUT (420)
#   hardening only: E2E_H2_MIN_AGE_SECONDS (900) and the E2E_H_* contract names at the top of hack/e2e/hardening.sh
#   finalizer only: E2E_FIN_UPGRADE (1; 0 skips the upgrade check), E2E_FIN_UPGRADE_TENANT, E2E_FIN_UPGRADE_SECONDS
#   (360), the E2E_FIN_* contract names at the top of hack/e2e/finalizer.sh, and the teardown collector's
#   TEARDOWN_TIMEOUT_S (300) and MAX_ERRORS_PER_OBJECT (1)
#   search only: E2E_SR_WAIT_SECONDS (300) and the E2E_SR_* contract names at the top of hack/e2e/search.sh
#
# Hygiene: the e2e reads Secrets only for their public ca.crt key (through a pipe, into a private temp file
# or sha256sum), the webhook serving Secret's public tls.crt (its serial), and, for provision 22, the pg-auth-app
# creationTimestamp. It never reads or decodes any other
# Secret data, except in the bootstrap group (hack/e2e/bootstrap.sh, whose header lists what it reads and how
# every value it must not show is kept out of the evidence). At the end we pattern-scan every evidence file and the collected tenant operator log for
# secret-looking content (private keys, passwords, tokens, credentials in URIs, JWTs, long key=value runs),
# and print only file:line positions of any hit, never the line.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
E2E="${ROOT}/hack/e2e"
CLUSTER_NAME="${CLUSTER_NAME:-tlm}"
CONTEXT="${KUBE_CONTEXT:-kind-${CLUSTER_NAME}}"
NEXUS_DIR="$(cd "${NEXUS_DIR:-${ROOT}/../nexus}" 2>/dev/null && pwd || echo "${NEXUS_DIR:-${ROOT}/../nexus}")"
ROOT_DOMAIN="${TLM_ROOT_DOMAIN:-127.0.0.1.nip.io}"
EVIDENCE_DIR="${E2E_EVIDENCE_DIR:-${ROOT}/.verification/e2e}"
QUIET_SECONDS="${E2E_QUIET_SECONDS:-300}"
RESTART_SETTLE="${E2E_RESTART_SETTLE_SECONDS:-60}"
READY_TIMEOUT="${E2E_READY_TIMEOUT:-900}"
ORDER_SLACK="${E2E_ORDER_SLACK_SECONDS:-0}"
GATEWAY_SVC="${E2E_GATEWAY_SERVICE_NAME:-tlm-gateway}"
POLL=3

OP_NS=tlm-system
OP_DEPLOY=tlm-tenant-operator
OP_SELECTOR=app.kubernetes.io/name=tlm-tenant-operator
OP_LEASE=tenant.tlm.quantaspace.com   # its holder is the tenant operator pod that reconciles
OBS_NS=platform-observability
T1=acme   # deploy/samples/tenant-free.yaml
T2=bravo  # hack/e2e/tenant-bravo.yaml
ALL_GROUPS=(contract provision state traffic mtls observability idempotency isolation plan catalog drift testblueprints deletion
  webhooks conflict bootstrap hardening finalizer failover search)

# traffic 46: "<method> <path> <service>" for every routed path, then the video-calls paths.
# traffic 40: "<service> <path type> <path> <port>" for every rule the tenant's HTTPRoutes must hold.
EXPECTED_RULES=("auth Exact /login 8443" "auth Exact /setup 8443" "workspace Exact /channels 8443"
  "workspace RegularExpression /channels/[^/]+/members 8443" "workspace Exact /members 8443" "messaging Exact /messages 8443"
  "messaging RegularExpression /channels/[^/]+/messages 8443" "realtime-gateway Exact /ws 8443")
VIDEO_RULES=("video-calls PathPrefix /rooms 8443")
# state 12: the applicable blueprints of the default catalog on a free Tenant without video-calls.
FREE_SERVICES=(auth messaging notification postgres realtime-gateway redis workspace)
ROUTE_CASES=("POST /login auth" "POST /setup auth" "GET /channels workspace" "POST /channels/abc/members workspace"
  "GET /members workspace" "POST /messages messaging" "GET /channels/abc/messages messaging" "GET /ws realtime-gateway")
VIDEO_CASES=("POST /rooms video-calls" "GET /rooms/abc video-calls")
# traffic 46, observability 52: the answer each routed case must get, as "<code>/<service>": the status code and the service the
# X-Nexus-Service response header names (answer_src). Every Nexus service checks a JWT before anything
# else, so our anonymous request gets 401 from the service that owns the path. auth's POST /login and POST /setup
# take no JWT: our body-less POSTs get 400 (invalid_request and invalid_token). Envoy never sends the header.
declare -A ROUTE_ANSWER=(["POST /login"]="400/auth" ["POST /setup"]="400/auth")
route_want() { local w="${ROUTE_ANSWER["$1 $2"]:-}"; printf '%s\n' "${w:-401/$3}"; }   # <method> <path> <service>
route_code() { local w; w="$(route_want "$@")"; printf '%s\n' "${w%%/*}"; }            # the code alone
# traffic 47 and 48: Envoy must answer these itself with 404.
UNKNOWN_CASES=("GET /nope" "GET /channels/abc")
INTERNAL_CASES=("GET /validate" "POST /users" "POST /publish" "GET /healthz" "GET /metrics")

TMP="$(mktemp -d)"
chmod 700 "${TMP}"
CA_FILE="${TMP}/root-ca.crt"
OPERATOR_SCALED_DOWN=0
OPERATOR_REPLICAS=1
PROBER_PID=""
OPLOG="${TMP}/operator.log"     # every tenant operator pod's log over the run (log 8)
SAVED_PODS=""                    # the pods in OPLOG, oldest first, as "<pod>.<restartCount>"
RUN_START_TS=""
START=${SECONDS}

# Executed by kubectl exec in a workspace pod (it has python3). argv: host port mode(tcp|tls) [connect timeout s, 5].
# tls connects without a client certificate and reports whether the server let a request through.
PROBE_PY='import socket, ssl, sys
host, port, mode = sys.argv[1], int(sys.argv[2]), sys.argv[3]
limit = float(sys.argv[4]) if len(sys.argv) > 4 else 5
try:
    s = socket.create_connection((host, port), timeout=limit)
except socket.timeout:
    print("TCP_TIMEOUT"); sys.exit(0)
except OSError as e:
    print("TCP_ERROR", type(e).__name__, e); sys.exit(0)
if mode == "tcp":
    print("TCP_CONNECTED"); sys.exit(0)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
try:
    t = ctx.wrap_socket(s, server_hostname=host)
    t.sendall(b"GET /healthz HTTP/1.1\r\nHost: " + host.encode() + b"\r\nConnection: close\r\n\r\n")
    data = t.recv(64)
    print("HTTP_RESPONSE" if data else "TLS_CLOSED_NO_DATA", data[:15])
except ssl.SSLError as e:
    print("TLS_FAILED", e.reason or e)
except OSError as e:
    print("TLS_FAILED", type(e).__name__, e)'

# ---------------------------------------------------------------------------------------------------
# Evidence and verdicts

EV=/dev/null
CUR=""
FILES=()
declare -A FILE_PASS=() FILE_FAIL=()

k() { kubectl --context "${CONTEXT}" --request-timeout=30s "$@"; }

# bg_kubectl <out file> <kubectl args ...>: starts the kubectl binary itself in the background, so BG_PID is
# kubectl's own PID. Backgrounding a shell function or a subshell gives the shell's PID instead, and killing it
# leaves kubectl running. KUBECTL_BIN overrides the binary (self-tests).
BG_PID=""
bg_kubectl() {
  local out="$1" bin="${KUBECTL_BIN:-}"
  shift
  [[ -n "${bin}" ]] || bin="$(type -P kubectl)" || return 1
  "${bin}" --context "${CONTEXT}" "$@" >"${out}" 2>&1 &
  BG_PID=$!
}

# stop_bg <pid>: TERM, up to 2s to exit, then KILL; any children go too. Safe on an empty or finished PID.
stop_bg() {
  local i
  [[ -n "${1:-}" ]] || return 0
  pkill -P "$1" 2>/dev/null
  kill "$1" 2>/dev/null
  for i in $(seq 10); do kill -0 "$1" 2>/dev/null || break; sleep 0.2; done
  kill -9 "$1" 2>/dev/null
  wait "$1" 2>/dev/null
  return 0
}

note() { printf '%s\n' "$*" | tee -a "${EV}"; }

# ev_open <file> <title>: starts an evidence file and makes it the current one.
ev_open() {
  CUR="$1"
  EV="${EVIDENCE_DIR}/$1"
  : >"${EV}"
  FILES+=("$1")
  FILE_PASS[$1]=0
  FILE_FAIL[$1]=0
  note "# $2"
  note "# $(date -u +%FT%TZ) context=${CONTEXT} tlm-platform=$(git_rev "${ROOT}") nexus=$(git_rev "${NEXUS_DIR}")"
  note "# Lines starting with \"\$ \" are the commands we ran; \"k\" is \"kubectl --context ${CONTEXT}\"."
}

git_rev() {
  local rev dirty=""
  rev="$(git -C "$1" rev-parse --short HEAD 2>/dev/null)" || { echo unknown; return; }
  [[ -n "$(git -C "$1" status --porcelain 2>/dev/null)" ]] && dirty="+dirty"
  echo "${rev}${dirty}"
}

# cmd "<shell text>": records the text, runs it, appends its output, and returns its status.
cmd() {
  printf '$ %s\n' "$1" | tee -a "${EV}"
  eval "$1" 2>&1 | tee -a "${EV}"
  return "${PIPESTATUS[0]}"
}

# quiet "<shell text>": records the text and runs it, keeping its output out of the evidence.
quiet() {
  printf '$ %s\n' "$1" >>"${EV}"
  eval "$1"
}

# check <label> <description> <status: 0 is PASS> [detail]
check() {
  local verdict=PASS
  if [[ "$3" -eq 0 ]]; then
    FILE_PASS[${CUR}]=$((FILE_PASS[${CUR}] + 1))
  else
    verdict=FAIL
    FILE_FAIL[${CUR}]=$((FILE_FAIL[${CUR}] + 1))
  fi
  note "${verdict} [$1] $2${4:+ -- $4}"
  [[ "$3" -eq 0 ]]
}

# wait_until <timeout seconds> <description> <command ...>: polls the command until it succeeds.
wait_until() {
  local timeout="$1" desc="$2" start=${SECONDS}
  shift 2
  printf '$ (poll every %ss, up to %ss) %s\n' "${POLL}" "${timeout}" "$*" >>"${EV}"
  until "$@" >/dev/null 2>&1; do
    if ((SECONDS - start >= timeout)); then
      note "  timed out after ${timeout}s waiting for ${desc}"
      return 1
    fi
    sleep "${POLL}"
  done
  note "  waited $((SECONDS - start))s for ${desc}"
}

epoch() { date -u -d "$1" +%s 2>/dev/null || echo 0; }

# ---------------------------------------------------------------------------------------------------
# Cluster reads

tenant_json() { k get tenant "$1" -o json; }

cond() { # cond <tenant> <type> <field: status|reason|message|lastTransitionTime>
  tenant_json "$1" | jq -r --arg t "$2" --arg f "$3" '[.status.conditions[]?|select(.type==$t)][0][$f] // empty'
}

tenant_ready() {
  tenant_json "$1" | jq -e '.status.phase=="Ready" and .status.observedGeneration==.metadata.generation and
    ([.status.conditions[]?|select(.type=="TenantReady" and .status=="True")]|length==1)' >/dev/null
}

# absent [-n <namespace>] <resource> <name>: the API server answered that the object doesn't exist. A failed read is
# not an answer, so it fails.
absent() { local out; out="$(k get "$@" --ignore-not-found -o name 2>/dev/null)" && [[ -z "${out}" ]]; }
tenant_absent() { absent tenant "$1"; }

# plural.group of a blueprint's target kind, through API discovery.
blueprint_resource() {
  local av kind group
  read -r av kind < <(k get serviceblueprint "$1" -o json | jq -r '"\(.spec.target.apiVersion) \(.spec.target.kind)"') || return 1
  group="${av%/*}"
  k get --raw "/apis/${av}" 2>/dev/null |
    jq -r --arg k "${kind}" --arg g "${group}" '.resources[]|select(.kind==$k and (.name|contains("/")|not))|"\(.name).\($g)"'
}

# blueprint name -> resource, for the blueprints whose target is served. Fills BP_RESOURCE.
declare -A BP_RESOURCE=()
load_blueprints() {
  local bp r
  BP_RESOURCE=()
  for bp in $(k get serviceblueprints -o jsonpath='{.items[*].metadata.name}'); do
    r="$(blueprint_resource "${bp}")" && [[ -n "${r}" ]] && BP_RESOURCE[${bp}]="${r}"
  done
}

child_json() { k -n "tenant-$1" get "${BP_RESOURCE[$2]}" "$2" -o json 2>/dev/null; }

# The tenant operator writes one HTTPRoute per routed blueprint, named after it, in tenant-<t>.
routes_json() {
  k -n "tenant-$1" get httproutes.gateway.networking.k8s.io -l app.kubernetes.io/managed-by=tlm-tenant-operator -o json 2>/dev/null
}

route_has_backend() { routes_json "$1" | jq -e --arg s "$2" '[.items[].spec.rules[].backendRefs[]?|select(.name==$s)]|length>0' >/dev/null; }

routed_services() { routes_json "$1" | jq -r '[.items[].spec.rules[].backendRefs[].name]|unique[]'; }

# "<route>: <type> <path> -> <service>:<port>" for every rule of every route, sorted.
route_rules_table() {
  routes_json "$1" | jq -r '.items[]|.metadata.name as $r|.spec.rules[]|
    "\($r): \(.matches[0].path.type) \(.matches[0].path.value) -> \(.backendRefs[0].name):\(.backendRefs[0].port)"' | sort
}

# video_ingress_gone <tenant>: no video-calls HTTPRoute, rule or BackendTLSPolicy.
video_ingress_gone() {
  ! btp_exists "$1" video-calls && ! k -n "tenant-$1" get httproutes.gateway.networking.k8s.io video-calls >/dev/null 2>&1 &&
    ! route_has_backend "$1" video-calls
}

# san_failures <tenant>: "<cluster> <count>" of envoy_cluster_ssl_fail_verify_san for the tenant's route
# clusters (httproute/tenant-<t>/<bp>/rule/<n>), summed over the proxy pods, read from each pod's stats port.
san_failures() {
  local pod
  for pod in $(k -n envoy-gateway-system get pods -l app.kubernetes.io/name=envoy,app.kubernetes.io/component=proxy \
    -o jsonpath='{.items[*].metadata.name}'); do
    k get --raw "/api/v1/namespaces/envoy-gateway-system/pods/${pod}:19001/proxy/stats/prometheus"
  done | grep -E "^envoy_cluster_ssl_fail_verify_san\{.*envoy_cluster_name=\"httproute/tenant-$1/" |
    sed -E 's/.*envoy_cluster_name="([^"]+)".* ([0-9.e+]+)$/\1 \2/' |
    awk '{ n[$1] += $2 } END { for (c in n) print c, n[c] }' | sort
}

btp_exists() { k -n "tenant-$1" get backendtlspolicies.gateway.networking.k8s.io "$2" >/dev/null 2>&1; }

# lease_holder <lease>: the pod that holds it. controller-runtime's holderIdentity is "<pod>_<uuid>"; it is empty
# after a leader stopped and before the next one takes over.
lease_holder() { k -n "${OP_NS}" get lease "$1" -o jsonpath='{.spec.holderIdentity}' 2>/dev/null | sed 's/_[^_]*$//'; }

# operator_pod: the tenant operator pod that leads. With several replicas, only this one reconciles.
operator_pod() { lease_holder "${OP_LEASE}"; }

# leader_changed <lease> <old pod>: a different pod leads. The old pod leading again under a new identity is not a
# takeover, and without an old leader there is nothing to compare with, so both fail.
leader_changed() { local p; p="$(lease_holder "$1")"; [[ -n "$2" && -n "${p}" && "${p}" != "$2" ]]; }
operator_pod_changed() { leader_changed "${OP_LEASE}" "$1"; }   # <old leader>

# JQ_SETTLED: the Deployment's own pods (not our probe pods that carry its label) are all running, none is
# terminating, and the leader is one of them. "rollout status" returns while the old pod is still stopping.
JQ_SETTLED='[.items[]|select(any(.metadata.ownerReferences[]?; .kind=="ReplicaSet"))] |
  length>0 and all(.metadata.deletionTimestamp==null and .status.phase=="Running") and any(.metadata.name==$leader)'
leader_settled() { k -n "${OP_NS}" get pods -l "$1" -o json | jq -e --arg leader "$(lease_holder "$2")" "${JQ_SETTLED}" >/dev/null; }   # <selector> <lease>
operator_settled() { leader_settled "${OP_SELECTOR}" "${OP_LEASE}"; }

# operator_rollout: waits for a tenant operator rollout, then for a new pod to lead.
operator_rollout() {
  cmd "k -n ${OP_NS} rollout status deploy/${OP_DEPLOY} --timeout=180s" &&
    wait_until 120 "a pod of the new rollout to lead" operator_settled
}

# operator_logs [kubectl logs args]: every tenant operator pod's log. "logs deploy/<name>" would pick one pod.
operator_logs() { k -n "${OP_NS}" logs -l "${OP_SELECTOR}" --all-containers --tail=-1 --max-log-requests=20 "$@"; }

operator_available() {
  [[ "$(k -n "${OP_NS}" get deploy "${OP_DEPLOY}" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" == True ]]
}

# operator_instances: "<pod>/<restartCount>" of each of the Deployment's pods. The same answer twice means that no
# replica was replaced or restarted in between, so every replica's counters kept counting.
operator_instances() {
  k -n "${OP_NS}" get pods -l "${OP_SELECTOR}" -o json | jq -r '[.items[]|select(any(.metadata.ownerReferences[]?; .kind=="ReplicaSet"))|
    "\(.metadata.name)/\([.status.containerStatuses[]?.restartCount]|add // 0)"]|sort|join(" ")'
}
operator_restarts() { k -n "${OP_NS}" get pods -l "${OP_SELECTOR}" -o jsonpath='{.items[*].status.containerStatuses[*].restartCount}'; }

# Resource versions and condition transition times of everything the tenant operator writes for a Tenant.
snapshot() {
  local t="$1" ns="tenant-$1" r
  tenant_json "${t}" | jq -r '"tenant/\(.metadata.name) rv=\(.metadata.resourceVersion)",
    (.status.conditions[]?|"tenant/\(.type) \(.status) ltt=\(.lastTransitionTime)")'
  k get extendednamespace "${t}" -o json | jq -r '"extendednamespace/\(.metadata.name) rv=\(.metadata.resourceVersion)"'
  for r in $(printf '%s\n' "${BP_RESOURCE[@]}" | sort -u) httproutes.gateway.networking.k8s.io backendtlspolicies.gateway.networking.k8s.io; do
    k -n "${ns}" get "${r}" -o json 2>/dev/null |
      jq -r --arg r "${r%%.*}" '.items[]|"\($r)/\(.metadata.name) rv=\(.metadata.resourceVersion)"'
  done
}

# What a Tenant's provisioning produced, without versions: kind/name and a hash of each spec (deletion 59).
inventory() {
  local t="$1" ns="tenant-$1" r
  local sorted='def s: walk(if type=="object" then to_entries|sort_by(.key)|from_entries else . end);'
  k get extendednamespace -l "tlm.quantaspace.com/tenant=${t}" -o json |
    jq -r "${sorted}"' .items[]|"extendednamespace/\(.metadata.name) spec=\(.spec|s|tojson)"'
  for r in $(printf '%s\n' "${BP_RESOURCE[@]}" | sort -u) httproutes.gateway.networking.k8s.io backendtlspolicies.gateway.networking.k8s.io; do
    k -n "${ns}" get "${r}" -o json 2>/dev/null |
      jq -r --arg r "${r%%.*}" "${sorted}"' .items[]|"\($r)/\(.metadata.name) spec=\(.spec|s|tojson)"'
  done | sort
}

# ---------------------------------------------------------------------------------------------------
# Gateway traffic

extract_ca() {
  printf '$ %s\n' "k -n platform-pki get secret platform-root-ca -o 'jsonpath={.data.ca\\.crt}' | base64 -d > \$CA   # public ca.crt only" >>"${EV}"
  k -n platform-pki get secret platform-root-ca -o 'jsonpath={.data.ca\.crt}' | base64 -d >"${CA_FILE}" 2>/dev/null
  [[ -s "${CA_FILE}" ]]
}

# gw <subdomain> <method> <path>: one request through the Gateway. Sets GW_CODE, GW_SVC (the X-Nexus-Service
# header, answer_src) and GW_UPSTREAM. GW_UPSTREAM is yes when Envoy forwarded the request
# (x-envoy-upstream-service-time), so a 404 with "no" came from Envoy itself.
gw() {
  local host="$1.${ROOT_DOMAIN}" data=()
  [[ "$2" == POST ]] && data=(-d '')
  printf '$ curl -sS -X %s%s --cacert "$CA" --resolve %s:443:127.0.0.1 -D headers -w %%{http_code} https://%s%s\n' \
    "$2" "${data[*]:+ -d ''}" "${host}" "${host}" "$3" >>"${EV}"
  GW_CODE="$(curl -sS -X "$2" "${data[@]}" --max-time 15 --cacert "${CA_FILE}" --resolve "${host}:443:127.0.0.1" \
    -D "${TMP}/h" -o "${TMP}/b" -w '%{http_code}' "https://${host}$3" 2>"${TMP}/e")" || GW_CODE="curl-error"
  GW_SVC="$(answer_src "${TMP}/h")"
  if grep -qi '^x-envoy-upstream-service-time:' "${TMP}/h" 2>/dev/null; then GW_UPSTREAM=yes; else GW_UPSTREAM=no; fi
  note "  -> ${GW_CODE} x-nexus-service=${GW_SVC:--} upstream=${GW_UPSTREAM} body=$(head -c 200 "${TMP}/b" 2>/dev/null | tr -d '\n') $(head -c 200 "${TMP}/e" | tr -d '\n')"
}

# answer_is <want> <code> <headers file>: <want> is an exact status code, or envoy5xx: a 5xx that Envoy produced
# itself: no x-envoy-upstream-service-time header and no X-Nexus-Service header. A service's own 5xx (503
# unavailable) always names the service, so it never counts.
answer_is() {
  if [[ "$1" == envoy5xx ]]; then
    [[ "$2" =~ ^5[0-9][0-9]$ ]] && ! grep -qi '^x-envoy-upstream-service-time:' "$3" 2>/dev/null && [[ -z "$(answer_src "$3")" ]]
  else
    [[ "$2" == "$1" ]]
  fi
}

gw_is() { # gw_is <subdomain> <method> <path> <code|envoy5xx>: one request, for polling
  local host="$1.${ROOT_DOMAIN}" data=() code h="${TMP}/poll-headers.${BASHPID}"
  [[ "$2" == POST ]] && data=(-d '')
  : >"${h}"
  code="$(curl -s -o /dev/null -D "${h}" -X "$2" "${data[@]}" --max-time 10 --cacert "${CA_FILE}" \
    --resolve "${host}:443:127.0.0.1" -w '%{http_code}' "https://${host}$3")"
  answer_is "$4" "${code}" "${h}"
}

expect_answer() { # expect_answer <label> <subdomain> <method> <path> <service>: route_want's answer, once
  local want
  want="$(route_want "$3" "$4" "$5")"
  gw "$2" "$3" "$4"
  [[ "${GW_CODE}/${GW_SVC}" == "${want}" ]]
  check "$1" "$3 https://$2.${ROOT_DOMAIN}$4 gives ${want%%/*} from $5 (X-Nexus-Service)" $? "got ${GW_CODE} service=${GW_SVC:-none}"
}

# gw_answer <subdomain> <method> <path>: prints "<code>/<X-Nexus-Service, or ->". Not recorded.
gw_answer() {
  local host="$1.${ROOT_DOMAIN}" data=() code svc f="${TMP}/answer.${BASHPID}"
  [[ "$2" == POST ]] && data=(-d '')
  : >"${f}.h"
  code="$(curl -s -o "${f}" -D "${f}.h" -X "$2" "${data[@]}" --max-time 10 --cacert "${CA_FILE}" --resolve "${host}:443:127.0.0.1" \
    -w '%{http_code}' "https://${host}$3")"
  svc="$(answer_src "${f}.h")"
  echo "${code:-000}/${svc:--}"
}

# answer_src <headers file>: the service that answered: the X-Nexus-Service header of the last response in a
# curl -D dump (every Nexus service sets it on every answer). Prints nothing when it is absent: Envoy's own
# answers (404 for an unrouted path, 5xx) never carry it.
answer_src() {
  tr -d '\r' <"$1" 2>/dev/null | awk 'toupper($0) ~ /^HTTP\// { s = "" }
    { i = index($0, ":"); if (i > 1 && tolower(substr($0, 1, i - 1)) == "x-nexus-service") { v = substr($0, i + 1); gsub(/^[ \t]+|[ \t]+$/, "", v); s = v } }
    END { if (s != "") print s }'
}

# gw_correct <subdomain> <method> <path> <service> [want]: want defaults to route_want's answer for the case.
gw_correct() { [[ "$(gw_answer "$1" "$2" "$3")" == "${5:-$(route_want "$2" "$3" "$4")}" ]]; }

# expect_answer_stable <label> <subdomain> <method> <path> <service>: the first request may retry for up to 15s
# (the Gateway programs a new route shortly after TenantReady); after the first correct answer, every one of
# the next 11 answers (one recorded with its body, then 10) must be that same answer. The correct answer is
# route_want's: 401 from <service> for an anonymous call, or 400 from auth on its unauthenticated paths (traffic 46).
expect_answer_stable() {
  local answers=() a bad=0 first i want
  want="$(route_want "$3" "$4" "$5")"
  wait_until 15 "the first ${want} from $5 on $3 $4" gw_correct "$2" "$3" "$4" "$5" "${want}"
  first=$?
  gw "$2" "$3" "$4"
  [[ "${GW_CODE}/${GW_SVC}" == "${want}" ]] || bad=1
  printf '$ %s\n' "for i in \$(seq 10); do curl -s -D - -X $3 --cacert \"\$CA\" --resolve $2.${ROOT_DOMAIN}:443:127.0.0.1 https://$2.${ROOT_DOMAIN}$4; done   # code/x-nexus-service" >>"${EV}"
  for i in $(seq 10); do
    a="$(gw_answer "$2" "$3" "$4")"
    answers+=("${a}")
    [[ "${a}" == "${want}" ]] || bad=1
  done
  note "  -> ${answers[*]}"
  [[ "${first}" -eq 0 && "${bad}" -eq 0 ]]
  check "$1" "$3 https://$2.${ROOT_DOMAIN}$4: ${want} from $5 within 15s, then 11 consecutive correct answers" $? "${answers[*]}"
}

# start_prober <subdomain> <file>: in a subshell, every 0.5s, POST /login and GET /members, one line per answer
# (route_want's: 400 from auth, 401 from workspace; neither runs bcrypt). stop_prober ends it and waits for it,
# so no process outlives the group.
start_prober() {
  local w_login w_members
  w_login="$(route_want POST /login auth)" w_members="$(route_want GET /members workspace)"
  : >"$2"
  touch "${TMP}/prober.on"
  (
    while [[ -e "${TMP}/prober.on" ]]; do
      echo "$(date -u +%T.%3N) POST /login want=${w_login} got=$(gw_answer "$1" POST /login)"
      echo "$(date -u +%T.%3N) GET /members want=${w_members} got=$(gw_answer "$1" GET /members)"
      sleep 0.5
    done >>"$2"
  ) &
  PROBER_PID=$!
}

stop_prober() {
  rm -f "${TMP}/prober.on"
  [[ -n "${PROBER_PID}" ]] && wait "${PROBER_PID}" 2>/dev/null
  PROBER_PID=""
}

expect_envoy_404() { # expect_envoy_404 <label> <subdomain> <method> <path>
  gw "$2" "$3" "$4"
  [[ "${GW_CODE}" == 404 && "${GW_UPSTREAM}" == no ]]
  check "$1" "$3 https://$2.${ROOT_DOMAIN}$4 gives 404 from Envoy (not forwarded)" $? "got ${GW_CODE} upstream=${GW_UPSTREAM}"
}

# ---------------------------------------------------------------------------------------------------
# Prometheus and Tempo, through the API server service proxy (read-only)

promq() {
  k get --raw "/api/v1/namespaces/${OBS_NS}/services/kps-prometheus:9090/proxy/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')"
}

# True once every scrape target in namespace $1 has a sample newer than epoch $2 + 1, and every Ready pod of the
# namespace (but our probe pods, which serve no metrics) is one of those targets. Without the second part, a
# new pod that Prometheus has not discovered yet has no "up" series, so its counters would go unread.
# The + 1: callers pass "date +%s", whole seconds rounded down, and "up" carries the scrape's start time, so a
# scrape that started up to 1s before the request ended would otherwise count as after it.
scraped_after() {
  local v pods seen p
  v="$(promq "min(timestamp(up{namespace=\"$1\"}))" | jq -r '.data.result[0].value[1] // 0')"
  awk -v v="${v}" -v t="$2" 'BEGIN { exit !(v > t + 1) }' || return 1
  pods="$(k -n "$1" get pods -l "!${PROBE_POD_LABEL}" -o json | jq -r "${JQ_READY_PODS}")" || return 1
  seen=" $(promq "timestamp(up{namespace=\"$1\"}) > $(($2 + 1))" | jq -r '[.data.result[].metric.pod // empty]|join(" ")') "
  for p in ${pods}; do [[ "${seen}" == *" ${p} "* ]] || return 1; done
}
PROBE_POD_LABEL=e2e.tlm.quantaspace.com/probe   # the bootstrap group's debug pods (PROBE_LABEL in bootstrap.sh)
JQ_READY_PODS='.items[]|select(.metadata.deletionTimestamp == null and .status.phase == "Running")
  |select([.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1)|.metadata.name' 

# gateway_requests_by_service <namespace>: as requests_by_service, without the tenant operator's own adminStatus
# polls (GET /users/status, called directly on the service, never through the Gateway).
gateway_requests_by_service() {
  promq "sum by (service) (http_requests_total{namespace=\"$1\"} unless http_requests_total{method=\"GET\",route=\"/users/status\"})" |
    jq -r '.data.result|sort_by(.metric.service)[]|"\(.metric.service) \(.value[1])"'
}
requests_by_service() { # namespace -> "service total" lines
  promq "sum by (service) (http_requests_total{namespace=\"$1\"})" |
    jq -r '.data.result|sort_by(.metric.service)[]|"\(.metric.service) \(.value[1])"'
}

tempo() { k get --raw "/api/v1/namespaces/${OBS_NS}/services/tempo:3200/proxy/$1"; }

# gateway_parent_link <service> <tenant> < trace JSON: prints one line describing a span of <service> with
# resource tenant=<tenant> whose parent span belongs to the gateway (service.name starting with GATEWAY_SVC),
# or nothing. It reads Tempo's v1 (batches) and v2 (resourceSpans) trace shapes.
gateway_parent_link() {
  jq -r --arg g "${GATEWAY_SVC}" --arg s "$1" --arg t "$2" '
    def res($k): [.resource.attributes[]?|select(.key==$k)|.value.stringValue][0] // "";
    def spans: [(.scopeSpans // .instrumentationLibrarySpans // [])[].spans[]];
    def attr($k): [.attributes[]?|select(.key==$k)|.value|(.stringValue // .intValue // .boolValue)][0];
    (.batches // .trace.batches // .resourceSpans // .trace.resourceSpans // [])
    | ([.[]|select(res("service.name")|startswith($g))|spans[]]) as $gw
    | ([.[]|select(res("service.name")==$s and res("tenant")==$t)|spans[]]) as $sv
    | [$sv[] as $c | $gw[] | select(.spanId==$c.parentSpanId)
       | "gateway span \"\(.name)\" http.status_code=\(attr("http.status_code")) upstream_cluster=\(attr("upstream_cluster")) -> \($s) span \"\($c.name)\" http.route=\($c|attr("http.route")) status=\($c|attr("http.response.status_code"))"][0] // empty'
}

# ---------------------------------------------------------------------------------------------------
# Tenant lifecycle helpers

apply_tenant() { # apply_tenant <file>
  cmd "k apply --server-side --field-manager=tlm-e2e -f ${1#"${ROOT}"/}"
}

tenant_file() { if [[ "$1" == "${T1}" ]]; then echo "${ROOT}/deploy/samples/tenant-free.yaml"; else echo "${E2E}/tenant-${1}.yaml"; fi; }

ensure_ready() { # ensure_ready <tenant ...>: applies a missing Tenant and waits for Ready.
  local t ok=0
  for t in "$@"; do
    k get tenant "${t}" >/dev/null 2>&1 || (cd "${ROOT}" && apply_tenant "$(tenant_file "${t}")")
  done
  for t in "$@"; do
    wait_until "${READY_TIMEOUT}" "Tenant ${t} Ready" tenant_ready "${t}" || ok=1
  done
  return "${ok}"
}

video_on() { tenant_json "$1" | jq -e '.spec.features["video-calls"].enabled==true' >/dev/null; }

# ensure_sample_state <tenant>: the state group asserts the sample as provisioned (plan free, no video-calls).
# A full run gets there from provision; a partial run starts from whatever the last run left (plan and traffic
# move acme to subscription with video-calls), so we put the sample state back first and say so.
ensure_sample_state() {
  local tj
  tj="$(tenant_json "$1")" || return 1
  if [[ "$(jq -r '.spec.plan // "free"' <<<"${tj}")" != free ]]; then
    note "  ${1} is on plan $(jq -r .spec.plan <<<"${tj}") from an earlier run; back to free for the sample's checks"
    cmd "k patch tenant $1 --type=merge -p '{\"spec\":{\"plan\":\"free\"}}'"
  fi
  ensure_video "$1" off || return 1
  wait_until "${READY_TIMEOUT}" "ExtendedNamespace $1 on plan free without video-calls" bash -c \
    "kubectl --context ${CONTEXT} get extendednamespace $1 -o json | jq -e '.spec.plan==\"free\" and (.spec.services|index(\"video-calls\")|not)' >/dev/null"
}

ensure_video() { # ensure_video <tenant> on|off
  if [[ "$2" == on ]] && ! video_on "$1"; then
    cmd "k patch tenant $1 --type=merge --patch-file hack/e2e/patch-video-on.yaml"
  elif [[ "$2" == off ]] && video_on "$1"; then
    cmd "k patch tenant $1 --type=merge --patch-file hack/e2e/patch-video-off.yaml"
  fi
  wait_until "${READY_TIMEOUT}" "Tenant $1 Ready with video-calls $2" tenant_ready "$1"
}

# track <command ...>: samples both Tenants' phase and NamespaceReady reason into PHASES, then runs the
# command. Wrapped around the waits of a catalog change so we can show the phases it went through.
PHASES=""
track() {
  local t
  for t in "${T1}" "${T2}"; do
    PHASES+="${t}:$(tenant_json "${t}" | jq -r '"\(.status.phase // "-")/NamespaceReady=\([.status.conditions[]?|select(.type=="NamespaceReady")][0]|"\(.status // "-"),\(.reason // "-")")"')"$'\n'
  done
  "$@"
}

# phases_check <label>: a catalog change may pass through Provisioning (NamespaceReady False/NamespaceProvisioning),
# but never Degraded.
phases_check() {
  note "  phases seen while waiting: $(grep . <<<"${PHASES}" | sort | uniq -c | tr -s ' \n' ' ')"
  ! grep -q ':Degraded/' <<<"${PHASES}"
  check "$1" "neither Tenant entered phase Degraded during the change (Provisioning is expected)" $?
  PHASES=""
}

scale_operator() {
  cmd "k -n ${OP_NS} scale deploy/${OP_DEPLOY} --replicas=$1"
}

cleanup() {
  declare -F sr_cleanup >/dev/null && sr_cleanup
  declare -F fo_cleanup >/dev/null && fo_cleanup
  declare -F fin_cleanup >/dev/null && fin_cleanup
  declare -F hd_cleanup >/dev/null && hd_cleanup
  declare -F bs_cleanup >/dev/null && bs_cleanup
  declare -F wh_cleanup >/dev/null && wh_cleanup
  if [[ -n "${PROBER_PID}" ]]; then
    rm -f "${TMP}/prober.on"
    kill "${PROBER_PID}" 2>/dev/null
    wait "${PROBER_PID}" 2>/dev/null
  fi
  if [[ "${OPERATOR_SCALED_DOWN}" -eq 1 ]]; then
    echo "==> restoring ${OP_DEPLOY} to ${OPERATOR_REPLICAS} replicas" >&2
    k -n "${OP_NS}" scale deploy/"${OP_DEPLOY}" --replicas="${OPERATOR_REPLICAS}" >&2 || true
  fi
  rm -rf "${TMP}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP   # so the EXIT trap restores what we changed

# save_operator_log: saves the log (since the run started) of every running tenant operator pod, and rebuilds OPLOG
# from all saves. We call it right before a pod goes away and at the end. A pod that is already saved is saved
# again, because a standby that we saw early may lead, or answer webhooks, later. While it terminates we keep the save
# we have: its container can go away during the read. A restarted container gets its own save.
save_operator_log() {
  local pod restarts deleted key dir="${TMP}/oplog"
  mkdir -p "${dir}"
  while read -r pod restarts deleted; do
    [[ -n "${pod}" ]] || continue
    key="${pod}.${restarts:-0}"
    [[ -z "${deleted}" || " ${SAVED_PODS} " != *" ${key} "* ]] || continue
    if k -n "${OP_NS}" logs "${pod}" --since-time="${RUN_START_TS}" >"${dir}/new" 2>&1; then
      mv "${dir}/new" "${dir}/${key}"
    else
      k -n "${OP_NS}" get pod "${pod}" >/dev/null 2>&1 || continue   # it went away between the list and the read
      cat "${dir}/new" >>"${dir}/${key}"   # the error is not JSON, so log 8 fails on the hole in the log
    fi
    [[ " ${SAVED_PODS} " == *" ${key} "* ]] || SAVED_PODS+="${SAVED_PODS:+ }${key}"
  done < <(k -n "${OP_NS}" get pods -l "${OP_SELECTOR}" \
    -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name} {.status.containerStatuses[0].restartCount} {.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null)
  for key in ${SAVED_PODS}; do cat "${dir}/${key}"; done >"${OPLOG}"
}

# secret_scan <file ...>: prints file:line of every line that looks like secret material, and never the line.
# Patterns: a private key header; a password assignment whose value is at least 6 characters up to a space, quote,
# comma or brace (so prose such as "a 5-byte password: 400 {"error":"weak_password"}" and a JSON error code
# are not one), and not a link, as in "Set your password: https://..." in a welcome email; an API token; a URI with user:password@; a JWT;
# a key/secret/token/credential field whose value is a long base64 or hex run. A value that starts with "/" is a
# file path (controller-runtime's certwatcher logs "key":"/tmp/k8s-webhook-server/serving-certs/tls.key"), not a key.
secret_scan() {
  local q="[\"']?"
  {
    grep -nHiE \
      -e 'BEGIN [A-Z ]*PRIVATE KEY' \
      -e 'api[-_]?token' \
      -e '[a-z][a-z0-9+.-]*://[^/[:space:]:@"]+:[^/[:space:]@"]+@' \
      -e 'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}' \
      -e "(secret|token|key|credential)[a-z_-]*${q}[[:space:]]*[=:][[:space:]]*${q}([A-Za-z0-9+_-][A-Za-z0-9+/_-]{31,}={0,2}|[0-9a-f]{32,})" \
      "$@" 2>/dev/null
    grep -nHiE "(password|passwd|pwd)${q}[[:space:]]*[=:][[:space:]]*${q}[^[:space:]\"',}]{6,}" "$@" 2>/dev/null |
      grep -viE "^[^:]+:[0-9]+:.*(password|passwd|pwd)${q}[[:space:]]*[=:][[:space:]]*https?://"
  } | cut -d: -f1,2 | sort -t: -k1,1 -k2,2n -u
}

# redact_admin_yaml < Tenant YAML: replaces the values of spec.admin's email, firstName and lastName (the only
# keys of those names in a Tenant), then any other email address or fixture admin name (redact_pii).
redact_admin_yaml() { sed -E 's/^([[:space:]]+(email|firstName|lastName):).*/\1 <redacted>/' | redact_pii; }

# ---------------------------------------------------------------------------------------------------
# Groups

group_contract() {
  ev_open 40-contract-fixtures.txt "Golden contract copy matches nexus (hack/sync-contract-fixtures.sh --check)"
  [[ -x "${ROOT}/hack/sync-contract-fixtures.sh" ]] || { check "contract" "hack/sync-contract-fixtures.sh exists" 1; return 0; }
  (cd "${ROOT}" && cmd "NEXUS_DIR=${NEXUS_DIR} hack/sync-contract-fixtures.sh --check")
  check "contract" "contract fixtures in operators/tenant match ${NEXUS_DIR}" $?
  return 0
}

# Fresh provisioning of both Tenants, then the dependsOn ordering evidence from T1.
group_provision() {
  ev_open 41-provisioning-order.txt "Fresh provisioning and dependsOn ordering (provision 22, 23; times for provision 33)"
  local t
  for t in "${T1}" "${T2}"; do
    if k get tenant "${t}" >/dev/null 2>&1; then
      note "Tenant ${t} exists from an earlier run; deleting it so the ordering evidence comes from a fresh provisioning"
      cmd "k delete tenant ${t} --wait=false"
      cmd "k wait --for=delete extendednamespace/${t} --timeout=300s"
      cmd "k wait --for=delete namespace/tenant-${t} --timeout=300s"
      cmd "k wait --for=delete tenant/${t} --timeout=60s"   # the finalizer goes after the namespace
    fi
  done
  local t0
  t0="$(date -u +%s)"
  (cd "${ROOT}" && apply_tenant deploy/samples/tenant-free.yaml && apply_tenant hack/e2e/tenant-bravo.yaml)
  for t in "${T1}" "${T2}"; do
    if ! wait_until "${READY_TIMEOUT}" "Tenant ${t} Ready" tenant_ready "${t}"; then
      check "provision 33" "Tenant ${t} reaches TenantReady" 1
      cmd "k get tenant ${t} -o yaml | redact_admin_yaml"
      return 1
    fi
    note "Tenant ${t} Ready $(( $(date -u +%s) - t0 ))s after apply (provision 33 wants under 600s)"
  done
  load_blueprints

  local ns="tenant-${T1}" tj
  tj="$(tenant_json "${T1}")"
  note "## provision 22: auth is created only after postgres is ready (tenant ${T1})"
  local pg_deployed cluster_ready pg_ready secret_ct auth_ct
  pg_deployed="$(child_json "${T1}" postgres | jq -r '[.status.conditions[]?|select(.type=="Deployed")][0].lastTransitionTime // empty')"
  quiet "k -n ${ns} get clusters.postgresql.cnpg.io -o json | jq '.items[]|{name:.metadata.name, ready:[.status.conditions[]?|select(.type==\"Ready\")][0]}'" |
    tee -a "${EV}" >/dev/null
  cluster_ready="$(k -n "${ns}" get clusters.postgresql.cnpg.io -o json | jq -r '[.items[].status.conditions[]?|select(.type=="Ready" and .status=="True")][0].lastTransitionTime // empty')"
  pg_ready="$(jq -r '[.status.conditions[]|select(.type=="PostgresServiceReady")][0].lastTransitionTime // empty' <<<"${tj}")"
  secret_ct="$(quiet "k -n ${ns} get secret pg-auth-app -o jsonpath='{.metadata.creationTimestamp}'")"
  auth_ct="$(child_json "${T1}" auth | jq -r '.metadata.creationTimestamp // empty')"
  local label ts ok
  for label in "PostgresInstance Deployed=True|${pg_deployed}" "CNPG Cluster Ready=True|${cluster_ready}" \
    "PostgresServiceReady=True|${pg_ready}" "Secret pg-auth-app created|${secret_ct}"; do
    ts="${label#*|}"
    [[ -n "${ts}" && -n "${auth_ct}" && $(epoch "${auth_ct}") -ge $(epoch "${ts}") ]]
    ok=$?
    check "provision 22" "AuthService created (${auth_ct:-missing}) not before ${label%%|*} (${ts:-missing})" "${ok}"
  done

  note "## provision 23: no child CR is created before any dependency's <Blueprint>ServiceReady=True transition"
  note "child | dependency | dependency ServiceReady ltt | child creationTimestamp | delta s | verdict (slack ${ORDER_SLACK}s)"
  local bp dep dep_ltt child_ct delta cond_type
  for bp in $(printf '%s\n' "${!BP_RESOURCE[@]}" | sort); do
    child_ct="$(child_json "${T1}" "${bp}" | jq -r '.metadata.creationTimestamp // empty')"
    [[ -n "${child_ct}" ]] || continue
    for dep in $(k get serviceblueprint "${bp}" -o jsonpath='{.spec.dependsOn[*]}'); do
      # The same rule as ServiceReadyConditionType: capitalise each "-" or "." segment, add ServiceReady.
      cond_type="$(jq -rn --arg b "${dep}" '[$b|splits("[-.]")|(.[0:1]|ascii_upcase)+.[1:]]|join("")+"ServiceReady"')"
      dep_ltt="$(jq -r --arg c "${cond_type}" '[.status.conditions[]|select(.type==$c and .status=="True")][0].lastTransitionTime // empty' <<<"${tj}")"
      delta=$(( $(epoch "${child_ct}") - $(epoch "${dep_ltt:-1970-01-01T00:00:00Z}") ))
      [[ -n "${dep_ltt}" && "${delta}" -ge $((-ORDER_SLACK)) ]]
      ok=$?
      note "${bp} | ${dep} | ${dep_ltt:-missing} | ${child_ct} | ${delta} | $([[ ${ok} -eq 0 ]] && echo ok || echo VIOLATION)"
      check "provision 23" "${bp} created ${delta}s after ${cond_type}=True" "${ok}"
    done
  done
  note "Note: the operator writes status after the walk that applies a child, so a child created in the same reconcile"
  note "that first saw its dependency ready can carry an earlier second than that condition's lastTransitionTime."
  return 0
}

# check_routes <tenant> <expected rule ...>: traffic 39 to 41 for every HTTPRoute of the Tenant.
check_routes() {
  local t="$1" host="$1.${ROOT_DOMAIN}" want got r rjson ok
  shift
  want="$(printf '%s\n' "$@" | sort)"
  cmd "route_rules_table ${t}"
  rjson="$(routes_json "${t}")"
  got="$(jq -r '.items[]|.spec.rules[]|"\(.backendRefs[0].name) \(.matches[0].path.type) \(.matches[0].path.value) \(.backendRefs[0].port)"' <<<"${rjson}" | sort)"
  [[ "${got}" == "${want}" ]]
  ok=$?   # captured first: the command substitutions in check's arguments reset $?
  check "traffic 40" "tenant-${t}: the rules of all its HTTPRoutes are exactly the default catalog's route table ($(grep -c . <<<"${want}") rules)" "${ok}" \
    "missing: $(comm -23 <(echo "${want}") <(echo "${got}") | tr '\n' ';') extra: $(comm -13 <(echo "${want}") <(echo "${got}") | tr '\n' ';')"
  [[ "$(jq -r '[.items[].metadata.name]|sort|join(" ")' <<<"${rjson}")" == "$(printf '%s\n' "$@" | awk '{print $1}' | sort -u | tr '\n' ' ' | sed 's/ $//')" ]]
  check "traffic 39" "tenant-${t}: one HTTPRoute per routed blueprint, named after it" $? "$(jq -r '[.items[].metadata.name]|join(",")' <<<"${rjson}")"
  for r in $(jq -r '.items[].metadata.name' <<<"${rjson}"); do
    jq -e --arg r "${r}" --arg h "${host}" --arg t "${t}" '.items[]|select(.metadata.name==$r)|
      (.spec.parentRefs|length==1) and
      (.spec.parentRefs[0]|.name=="tlm-gateway" and .namespace=="envoy-gateway-system" and .sectionName=="https" and (.kind // "Gateway")=="Gateway") and
      (.spec.hostnames==[$h]) and ([.spec.rules[].backendRefs[].name]|unique==[$r]) and
      ([.metadata.ownerReferences[]?|select(.kind=="Tenant" and .name==$t and .controller==true and .blockOwnerDeletion==true)]|length==1) and
      .metadata.labels["app.kubernetes.io/managed-by"]=="tlm-tenant-operator" and .metadata.labels["tlm.quantaspace.com/tenant"]==$t and
      .metadata.labels["tlm.quantaspace.com/service"]==$r and ([.spec.rules[]|.name // ""|startswith($r + "-")]|all)' \
      <<<"${rjson}" >/dev/null
    check "traffic 39" "HTTPRoute tenant-${t}/${r}: parent tlm-gateway (https), hostname ${host}, only backend ${r}, owned by Tenant ${t}, labels and rule names ${r}-*" $?
    jq -e --arg r "${r}" '.items[]|select(.metadata.name==$r)|. as $o|
      [.status.parents[]?|select(.parentRef.name=="tlm-gateway")|.conditions[]|
        select((.type=="Accepted" or .type=="ResolvedRefs") and .status=="True" and .observedGeneration==$o.metadata.generation)]|length==2' \
      <<<"${rjson}" >/dev/null
    check "traffic 41" "HTTPRoute tenant-${t}/${r}: Accepted=True and ResolvedRefs=True for the current generation" $?
  done
  ! k -n "tenant-${t}" get httproutes.gateway.networking.k8s.io tenant >/dev/null 2>&1
  check "traffic 39" "tenant-${t}: the old single route tenant-${t}/tenant is gone" $?
  local n_routes n_btp msg
  n_routes="$(jq '.items|length' <<<"${rjson}")"
  n_btp="$(k -n "tenant-${t}" get backendtlspolicies.gateway.networking.k8s.io -l app.kubernetes.io/managed-by=tlm-tenant-operator -o name | grep -c .)"
  msg="$(cond "${t}" IngressReady message)"
  [[ "$(cond "${t}" IngressReady status)" == True &&
    "${msg}" == "${n_routes} HTTPRoutes accepted by envoy-gateway-system/tlm-gateway (listener https); ${n_btp} BackendTLSPolicies accepted" ]]
  ok=$?
  check "traffic 41" "Tenant ${t}: IngressReady=True ($(cond "${t}" IngressReady message))" "${ok}"
}

# has_service_series <namespace> <service ...>: every service has a non-zero http_requests_total in Prometheus.
has_service_series() {
  local ns="$1" have s
  shift
  have="$(requests_by_service "${ns}" | awk '$2 > 0 {print $1}')"
  for s in "$@"; do grep -qx "${s}" <<<"${have}" || return 1; done
}

# jq rules of the state group, shared with --self-test so both run the same filters.
# state 6 (arg n): object n has exactly one Apply entry in managedFields, from tlm-tenant-operator, on the main resource.
JQ_SINGLE_APPLY='.items[]|select(.metadata.name==$n)|[.metadata.managedFields[]|select(.operation=="Apply")]|
  length==1 and .[0].manager=="tlm-tenant-operator" and ((.[0].subresource // "")=="")'
# state 12 (args t, want = JSON array of names): the ExtendedNamespace spec of a free Tenant.
JQ_ENS_SPEC='.spec.tenantName==$t and .spec.plan=="free" and ((.spec.services|sort)==($want|fromjson))'
# state 13 (args t, uid): one controller owner reference to the Tenant, with blockOwnerDeletion.
JQ_ENS_OWNER='[.metadata.ownerReferences[]?|select(.apiVersion=="tlm.quantaspace.com/v1alpha1" and .kind=="Tenant" and
  .name==$t and .uid==$uid and .controller==true and .blockOwnerDeletion==true)]|length==1'
# state 35 (arg b): "<kind> <ready> <replicas>" of the Deployment or StatefulSet named b, or "none 0 0".
JQ_WORKLOAD='[.items[]|select(.metadata.name==$b)][0]|
  if . == null then "none 0 0" else "\(.kind) \(.status.readyReplicas // 0) \(.spec.replicas // 1)" end'
# state 36: observedGeneration everywhere equals the generation, and every condition has a reason and a message.
JQ_CONDITIONS='.metadata.generation as $g | (.status.observedGeneration==$g) and
  ([.status.conditions[]|select(.observedGeneration!=$g or (.reason//"")=="" or (.message//"")=="")]|length==0)'
# state 38: exactly one AdminProvisioned condition, owned by the onboarding controller.
# Both controllers write status with the same field manager, so managedFields cannot tell them apart. We judge
# ownership by the reason instead: only the onboarding reconciler sets these reasons (rollup.Apply never touches
# AdminProvisioned). The onboarding flags, when set, are true (they are omitempty booleans).
ONBOARDING_REASONS='["WaitingForTenantReady","NoProvisionHook","OnboardingHookConflict","SmokeCheckFailed","ProvisionFailed",
  "ProvisionRejected","SecretConflict","InvitationPending","InvitationFailed","InvitationSent","InvitationNotSent","AdminActivated"]'
JQ_ADMIN_ONBOARDED="${ONBOARDING_REASONS}"' as $r | [.status.conditions[]?|select(.type=="AdminProvisioned")] as $c |
  ($c|length==1) and ($c[0]|(.status=="True" or .status=="False") and ((.reason//"") as $x|$r|index($x)!=null) and (.message//"")!="") and
  ([.status|(.adminProvisioned, .invitationSent, .adminActivated)|select(.!=null and .!=true)]|length==0)'
# observability 52: true when no rule of any HTTPRoute would match /users or /users/status (Exact, PathPrefix or regex).
JQ_ROUTES_NO_USERS='[.items[]?.spec.rules[]?.matches[]?.path|select(.!=null) as $m | ("/users","/users/status") as $p |
  ($m.value//"/") as $v | select(
    (($m.type//"PathPrefix")=="Exact" and $v==$p) or
    (($m.type//"PathPrefix")=="PathPrefix" and (($v|rtrimstr("/")) as $b|$b=="" or $p==$b or ($p|startswith($b+"/")))) or
    ($m.type=="RegularExpression" and ($p|test("^(?:"+$v+")$"))))]|length==0'

# Saved state of both settled Tenants, before any change (state 6, 7, 12, 13, 34, 35, 36, 38).
group_state() {
  ev_open 54-tenant-state.txt "Settled Tenant state: SSA managers, RBAC, ExtendedNamespace, status (state 6, 7, 12, 13, 34, 35, 36, 38)"
  ensure_ready "${T1}" "${T2}" || { check "setup" "both Tenants Ready" 1; return 0; }
  ensure_sample_state "${T1}" || { check "setup" "Tenant ${T1} back on the sample state (plan free, no video-calls)" 1; return 0; }
  load_blueprints
  local t ns tj r name ok out sa="system:serviceaccount:${OP_NS}:tlm-tenant-operator"
  for t in "${T1}" "${T2}"; do
    ns="tenant-${t}"
    note "## Tenant ${t} (spec.admin redacted)"
    cmd "k get tenant ${t} -o yaml | redact_admin_yaml"
    tj="$(tenant_json "${t}")"

    note "## state 6: server-side apply managers (manager, operation, apiVersion, subresource; fieldsV1 not printed)"
    for r in extendednamespace $(printf '%s\n' "${BP_RESOURCE[@]}" | sort -u) httproutes.gateway.networking.k8s.io backendtlspolicies.gateway.networking.k8s.io; do
      if [[ "${r}" == extendednamespace ]]; then
        out="$(k get extendednamespace "${t}" --show-managed-fields -o json | jq -c '{items: [.]}')"
      else
        out="$(k -n "${ns}" get "${r}" --show-managed-fields -o json 2>/dev/null)"
      fi
      for name in $(jq -r '.items[].metadata.name' <<<"${out}"); do
        if [[ "${r}" == extendednamespace ]]; then
          printf '$ %s\n' "k get extendednamespace ${name} --show-managed-fields -o json | jq -c '.metadata.managedFields[]|{manager,operation,apiVersion,subresource}'" >>"${EV}"
        else
          printf '$ %s\n' "k -n ${ns} get ${r} ${name} --show-managed-fields -o json | jq -c '.metadata.managedFields[]|{manager,operation,apiVersion,subresource}'" >>"${EV}"
        fi
        jq -c --arg n "${name}" '.items[]|select(.metadata.name==$n)|.metadata.managedFields[]|{manager,operation,apiVersion,subresource}' <<<"${out}" | tee -a "${EV}"
        jq -e --arg n "${name}" "${JQ_SINGLE_APPLY}" <<<"${out}" >/dev/null
        check "state 6" "${r%%.*}/${name} (${ns}): exactly one Apply manager, tlm-tenant-operator" $?
      done
    done

    note "## state 12, 13: ExtendedNamespace ${t} (spec, ownerReferences, status)"
    out="$(cmd "k get extendednamespace ${t} -o json | jq '{spec, ownerReferences: .metadata.ownerReferences, status}'")"
    out="$(k get extendednamespace "${t}" -o json)"
    jq -e --arg t "${t}" --arg want "$(printf '%s\n' "${FREE_SERVICES[@]}" | jq -R . | jq -sc .)" "${JQ_ENS_SPEC}" <<<"${out}" >/dev/null
    check "state 12" "ExtendedNamespace ${t}: tenantName ${t}, plan free, services exactly ${FREE_SERVICES[*]} (no video-calls)" $? \
      "tenantName $(jq -r .spec.tenantName <<<"${out}"), plan $(jq -r .spec.plan <<<"${out}"), services $(jq -c .spec.services <<<"${out}")"
    jq -e --arg t "${t}" --arg uid "$(jq -r .metadata.uid <<<"${tj}")" "${JQ_ENS_OWNER}" <<<"${out}" >/dev/null
    check "state 13" "ExtendedNamespace ${t} has a controller owner reference to Tenant ${t} with blockOwnerDeletion" $?

    note "## state 34: status.url"
    [[ "$(jq -r .status.url <<<"${tj}")" == "https://$(jq -r .spec.subdomain <<<"${tj}").${ROOT_DOMAIN}" ]]
    ok=$?
    check "state 34" "Tenant ${t}: status.url is https://$(jq -r .spec.subdomain <<<"${tj}").${ROOT_DOMAIN}" "${ok}" "$(jq -r .status.url <<<"${tj}")"

    note "## state 35: status.services[] against the release workloads (named after the blueprint; postgres has none: CNPG owns its pods, so 0/0)"
    note "blueprint | status ready/desired | workload | workload ready/replicas"
    local svc_lines line bp sr sd wk wr wd
    cmd "k -n ${ns} get deploy,sts -o custom-columns=KIND:.kind,NAME:.metadata.name,REPLICAS:.spec.replicas,READY:.status.readyReplicas"
    svc_lines="$(jq -r '.status.services[]|"\(.name) \(.readyReplicas) \(.desiredReplicas)"' <<<"${tj}")"
    while read -r bp sr sd; do
      [[ -n "${bp}" ]] || continue
      line="$(k -n "${ns}" get deploy,sts -o json | jq -r --arg b "${bp}" "${JQ_WORKLOAD}")"
      read -r wk wr wd <<<"${line}"
      note "${bp} | ${sr}/${sd} | ${wk} | ${wr}/${wd}"
      [[ "${sr}" == "${wr}" && "${sd}" == "${wd}" ]]
      check "state 35" "Tenant ${t}: services[${bp}] ${sr}/${sd} matches ${wk} ${wr}/${wd}" $?
    done <<<"${svc_lines}"
    [[ "$(jq -r '[.status.services[].name]|sort|join(" ")' <<<"${tj}")" == "${FREE_SERVICES[*]}" ]]
    ok=$?
    check "state 35" "Tenant ${t}: services[] lists every applicable blueprint" "${ok}" "$(jq -c '[.status.services[].name]' <<<"${tj}")"

    note "## state 36: conditions (type | status | reason | message | observedGeneration), generation $(jq -r .metadata.generation <<<"${tj}")"
    jq -r '.status.conditions[]|"\(.type) | \(.status) | \(.reason) | \(.message) | \(.observedGeneration)"' <<<"${tj}" | tee -a "${EV}"
    jq -e "${JQ_CONDITIONS}" <<<"${tj}" >/dev/null
    check "state 36" "Tenant ${t}: status.observedGeneration and every condition's observedGeneration equal metadata.generation, each with a reason and a message" $?

    note "## state 38: AdminProvisioned is present and owned by the onboarding controller"
    jq -r '.status.conditions[]?|select(.type=="AdminProvisioned")|"AdminProvisioned | \(.status) | \(.reason)"' <<<"${tj}" | tee -a "${EV}"
    jq -e "${JQ_ADMIN_ONBOARDED}" <<<"${tj}" >/dev/null
    check "state 38" "Tenant ${t}: one AdminProvisioned condition with an onboarding-controller reason and a message; onboarding flags, when set, are true" $? \
      "same field manager for both controllers, so ownership is judged by the reason"
  done

  note "## state 7: the operator's RBAC"
  cmd "k get clusterrole tlm-tenant-operator -o yaml"
  local verb res want got
  # The operator may get Secrets in a tenant namespace by name, never list or watch them.
  for c in "list secrets ${T1} no" "watch secrets ${T1} no" "list configmaps ${T1} no" "create deployments.apps ${T1} no" \
    "patch tenants.tlm.quantaspace.com/status - yes" "create httproutes.gateway.networking.k8s.io ${T1} yes"; do
    read -r verb res t want <<<"${c}"
    if [[ "${t}" == - ]]; then
      got="$(cmd "k auth can-i ${verb} ${res%/status} --subresource=status --as=${sa}" | tail -1)"
    else
      got="$(cmd "k auth can-i ${verb} ${res} -n tenant-${t} --as=${sa}" | tail -1)"
    fi
    [[ "${got}" == "${want}" ]]
    ok=$?
    check "state 7" "tlm-tenant-operator can-i ${verb} ${res}$([[ ${t} == - ]] || echo " in tenant-${t}"): ${want}" "${ok}" "got ${got}"
  done
  note "## state 7: both operators may hold a leader Lease in ${OP_NS} and nowhere else, and may not delete one"
  for sa in tlm-tenant-operator tlm-extended-namespace-operator; do
    printf '$ %s\n' "for each verb and namespace: k auth can-i <verb> leases.coordination.k8s.io -n <namespace> --as=system:serviceaccount:${OP_NS}:${sa}" >>"${EV}"
    got="$(lease_access "${sa}" "${OP_NS}")"
    [[ "${got}" == "get=yes list=yes watch=yes create=yes update=yes patch=yes delete=no" ]]
    check "state 7" "${sa}: every Lease verb but delete in ${OP_NS}" $? "${got}"
    got="$(lease_access "${sa}" "tenant-${T1}")"
    [[ "${got}" == "get=no list=no watch=no create=no update=no patch=no delete=no" ]]
    check "state 7" "${sa}: no Lease verb in tenant-${T1}" $? "${got}"
  done
  return 0
}

# lease_access <ServiceAccount> <namespace>: "<verb>=<yes|no>" for each verb on Leases. An error is neither.
lease_access() {
  local verb out=""
  for verb in get list watch create update patch delete; do
    out+="${out:+ }${verb}=$(k auth can-i "${verb}" leases.coordination.k8s.io -n "$2" --as="system:serviceaccount:${OP_NS}:$1" 2>&1 | tail -1)"
  done
  printf '%s\n' "${out}"
}

group_traffic() {
  ev_open 42-gateway-traffic.txt "HTTPRoutes and traffic through the Gateway (traffic 39 to 41, 46 to 51)"
  ensure_ready "${T1}" "${T2}" || { check "setup" "both Tenants Ready" 1; return 0; }
  ensure_video "${T1}" on || { check "setup" "Tenant ${T1} Ready with video-calls" 1; return 0; }
  ensure_video "${T2}" off
  extract_ca || { check "setup" "root CA extracted" 1; return 0; }
  note "## traffic 39 to 41: one HTTPRoute per routed blueprint, each accepted; IngressReady rolls them up"
  check_routes "${T1}" "${EXPECTED_RULES[@]}" "${VIDEO_RULES[@]}"
  check_routes "${T2}" "${EXPECTED_RULES[@]}"

  local c m p s
  note "## traffic 46: each routed path reaches its service over mutual TLS (401 from the service named in X-Nexus-Service for an anonymous call; 400 from auth on POST /login and POST /setup)"
  for c in "${ROUTE_CASES[@]}" "${VIDEO_CASES[@]}"; do
    read -r m p s <<<"${c}"
    expect_answer_stable "traffic 46" "${T1}" "${m}" "${p}" "${s}"
  done
  note "## traffic 47: unknown paths"
  for c in "${UNKNOWN_CASES[@]}"; do read -r m p <<<"${c}"; expect_envoy_404 "traffic 47" "${T1}" "${m}" "${p}"; done

  note "## traffic 48: internal endpoints are not reachable, and the services' request counters do not move"
  local before after t_req
  # New pods' series appear in Prometheus only after their first scrape, so we wait until every routed
  # service has a non-empty counter, and then for one more scrape, before we take the "before" sample.
  # shellcheck disable=SC2046 # one argument per routed service
  wait_until 180 "http_requests_total for every routed service of ${T1}" has_service_series "tenant-${T1}" $(routed_services "${T1}")
  wait_until 120 "a scrape of tenant-${T1} after the traffic 46 requests" scraped_after "tenant-${T1}" "$(date -u +%s)"
  before="$(quiet "gateway_requests_by_service tenant-${T1}")"
  note "request totals before: $(tr '\n' ';' <<<"${before}")"
  for c in "${INTERNAL_CASES[@]}"; do read -r m p <<<"${c}"; expect_envoy_404 "traffic 48" "${T1}" "${m}" "${p}"; done
  t_req="$(date -u +%s)"
  wait_until 120 "a scrape of tenant-${T1} after the internal requests" scraped_after "tenant-${T1}" "${t_req}"
  after="$(quiet "gateway_requests_by_service tenant-${T1}")"
  note "request totals after:  $(tr '\n' ';' <<<"${after}")"
  [[ -n "${before}" && "${before}" == "${after}" ]]
  check "traffic 48" "no service's http_requests_total moved during the internal requests (the operator's GET /users/status polls left out)" $?

  note "## traffic 49: a host that is no Tenant's"
  expect_envoy_404 "traffic 49" nobody POST /login

  note "## traffic 50: each host reaches only its own namespace (per-tenant /login counters)"
  local a1 a2 b1 b2 i lc t0
  lc="$(route_code POST /login auth)"
  wait_until 15 "the first ${lc} on ${T2}/login" gw_correct "${T2}" POST /login auth
  # login_count reads each counter only after a scrape of its namespace that started after the given time, so the
  # baseline holds every request so far (that first one on ${T2} included) and a series a stalled Prometheus
  # dropped is never read as 0.
  for t in "${T1}" "${T2}"; do
    t0="$(date -u +%s)"
    a1="$(login_count "${T1}" "${t0}")"; a2="$(login_count "${T2}" "${t0}")"
    for i in 1 2 3; do gw "${t}" POST /login; done
    t_req="$(date -u +%s)"
    b1="$(login_count "${T1}" "${t_req}")"; b2="$(login_count "${T2}" "${t_req}")"
    note "  /login ${lc} counters: ${T1} ${a1:-unread} -> ${b1:-unread}, ${T2} ${a2:-unread} -> ${b2:-unread}"
    if [[ "${t}" == "${T1}" ]]; then
      counter_rose "${a1}" "${b1}" 3 && counter_same "${a2}" "${b2}"
    else
      counter_rose "${a2}" "${b2}" 3 && counter_same "${a1}" "${b1}"
    fi
    check "traffic 50" "3 requests to ${t}.${ROOT_DOMAIN}/login are counted by tenant-${t}'s auth only" $?
  done

  note "## traffic 51: /rooms on a Tenant without video-calls"
  expect_envoy_404 "traffic 51" "${T2}" POST /rooms
  return 0
}

group_mtls() {
  ev_open 43-backend-mtls.txt "Backend TLS: CA copies, client certificates required, Envoy verifies the backend (mtls 42 CA refs, 44, 45)"
  ensure_ready "${T1}" || { check "setup" "Tenant ${T1} Ready" 1; return 0; }
  ensure_video "${T1}" on
  extract_ca || { check "setup" "root CA extracted" 1; return 0; }
  local ns="tenant-${T1}" root_hash ca_hash svc host out t
  note "## mtls 42: each BackendTLSPolicy takes its CA from the service's own cert-manager Secret <bp>-tls (key ca.crt)"
  note "We read only the public ca.crt key, through a pipe into sha256sum; tls.key is never read."
  root_hash="$(sha256sum <"${CA_FILE}" | cut -d' ' -f1)"
  note "sha256(platform-pki/platform-root-ca ca.crt) = ${root_hash}"
  for t in "${T1}" "${T2}"; do
    cmd "k -n tenant-${t} get backendtlspolicies -o json | jq -r '.items[]|\"\\(.metadata.name) target=\\(.spec.targetRefs[0].name) hostname=\\(.spec.validation.hostname) ca=\\([.spec.validation.caCertificateRefs[]|\"\\(.group)/\\(.kind)/\\(.name)\"]|join(\",\")) accepted=\\([.status.ancestors[]?.conditions[]?|select(.type==\"Accepted\")|.status]|join(\",\"))\"'"
    for svc in $(routed_services "${t}"); do
      k -n "tenant-${t}" get backendtlspolicies "${svc}" -o json | jq -e --arg h "${svc}.tenant-${t}.svc.cluster.local" --arg s "${svc}-tls" \
        '.spec.validation.hostname==$h and (.spec.validation.caCertificateRefs==[{"group":"","kind":"Secret","name":$s}])' >/dev/null
      check "mtls 42" "BackendTLSPolicy tenant-${t}/${svc}: hostname ${svc}.tenant-${t}.svc.cluster.local, caCertificateRefs [Secret ${svc}-tls]" $?
      ca_hash="$(quiet "k -n tenant-${t} get secret ${svc}-tls -o 'jsonpath={.data.ca\\.crt}' | base64 -d | sha256sum | cut -d' ' -f1")"
      note "sha256(tenant-${t}/${svc}-tls ca.crt) = ${ca_hash}"
      [[ "${ca_hash}" == "${root_hash}" ]]
      check "mtls 42" "tenant-${t}/${svc}-tls ca.crt equals the platform root CA" $?
    done
  done

  note "## mtls 44: tenant services require a client certificate on 8443 (probe from the workspace pod, no client cert)"
  note "PROBE_PY (run with python3 -c, argv host port mode):"
  note "${PROBE_PY}"
  for svc in $(routed_services "${T1}"); do
    host="${svc}.${ns}.svc.cluster.local"
    out="$(cmd "k -n ${ns} exec deploy/workspace -- python3 -c \"\$PROBE_PY\" ${host} 8443 tls")"
    [[ "${out}" == *TLS_FAILED* ]]
    check "mtls 44" "TLS to ${host}:8443 without a client certificate fails" $? "${out##*$'\n'}"
  done

  note "## mtls 45: Envoy verifies the backend hostname (tamper test with the tenant operator scaled to 0)"
  OPERATOR_REPLICAS="$(k -n "${OP_NS}" get deploy "${OP_DEPLOY}" -o jsonpath='{.spec.replicas}')"
  local good wrong="wrong.${ns}.svc.cluster.local"
  good="$(k -n "${ns}" get backendtlspolicies auth -o jsonpath='{.spec.validation.hostname}')"
  save_operator_log
  OPERATOR_SCALED_DOWN=1
  scale_operator 0
  wait_until 120 "the tenant operator pods to go" bash -c "[[ -z \"\$(kubectl --context ${CONTEXT} -n ${OP_NS} get pods -l ${OP_SELECTOR} -o name)\" ]]"
  cmd "k -n ${ns} patch backendtlspolicies auth --type=merge -p '{\"spec\":{\"validation\":{\"hostname\":\"${wrong}\"}}}'"
  # Pooled upstream connections keep the old validation for about 15s, so we keep sampling until Envoy
  # itself answers 5xx (no service header, not forwarded), for up to 60s, and FAIL if it never does.
  wait_until 60 "POST /login to fail with a 5xx from Envoy" gw_is "${T1}" POST /login envoy5xx
  local poll=$?
  gw "${T1}" POST /login
  [[ "${poll}" -eq 0 ]] && answer_is envoy5xx "${GW_CODE}" "${TMP}/h"
  local ok=$?
  check "mtls 45" "with hostname ${wrong}, /login gives a 5xx from Envoy (no X-Nexus-Service, not forwarded)" "${ok}" \
    "poll $([[ ${poll} -eq 0 ]] && echo saw || echo never saw) one in 60s; last answer ${GW_CODE} upstream=${GW_UPSTREAM}"
  expect_answer "mtls 45" "${T1}" GET /channels workspace   # the other services are unaffected
  scale_operator "${OPERATOR_REPLICAS}"
  wait_until 180 "the tenant operator Available" operator_available
  OPERATOR_SCALED_DOWN=0
  wait_until 120 "the operator to restore the auth hostname" \
    bash -c "[[ \"\$(kubectl --context ${CONTEXT} -n ${ns} get backendtlspolicies auth -o jsonpath='{.spec.validation.hostname}')\" == ${good} ]]"
  check "mtls 45" "the tenant operator restored hostname ${good}" $?
  wait_until 90 "POST /login to give $(route_code POST /login auth) again" gw_is "${T1}" POST /login "$(route_code POST /login auth)"
  expect_answer "mtls 45" "${T1}" POST /login auth
  return 0
}

group_observability() {
  ev_open 44-observability.txt "Prometheus and Tempo for gateway traffic (observability 52, 53)"
  ensure_ready "${T1}" || { check "setup" "Tenant ${T1} Ready" 1; return 0; }
  ensure_video "${T1}" on
  extract_ca || { check "setup" "root CA extracted" 1; return 0; }
  local c m p s route code t_req res
  note "## traffic: one request per routed path on ${T1}"
  for c in "${ROUTE_CASES[@]}" "${VIDEO_CASES[@]}"; do read -r m p s <<<"${c}"; gw "${T1}" "${m}" "${p}"; done
  t_req="$(date -u +%s)"
  wait_until 120 "a scrape of tenant-${T1} after the requests" scraped_after "tenant-${T1}" "${t_req}"

  note "## observability 52: http_requests_total{tenant=\"${T1}\"} by service and route: code 401 from each JWT-protected path, 400 from auth's POST /login and POST /setup"
  res="$(cmd "promq 'sum by (service, route, code) (http_requests_total{namespace=\"tenant-${T1}\",tenant=\"${T1}\"})' | jq -r '.data.result|sort_by(.metric.service,.metric.route)[]|\"\\(.metric.service) \\(.metric.route) \\(.metric.code) \\(.value[1])\"'")"
  for c in "${ROUTE_CASES[@]}" "${VIDEO_CASES[@]}"; do
    read -r m p s <<<"${c}"
    route="$(sed -E 's#/abc(/|$)#/{id}\1#' <<<"${p}")"
    code="$(route_code "${m}" "${p}" "${s}")"
    grep -qE "^${s} ${route//[\{\}]/.} ${code} [1-9]" <<<"${res}"
    check "observability 52" "series service=${s} route=${route} code=${code} tenant=${T1} has samples" $?
  done
  res="$(cmd "promq 'count(http_requests_total{namespace=~\"tenant-(${T1}|${T2})\",route=~\"/validate|/publish|/healthz|/metrics\"})' | jq -r '.data.result|length'")"
  [[ "${res##*$'\n'}" == 0 ]]
  check "observability 52" "no http_requests_total series for the internal paths (/validate, /publish, /healthz, /metrics) in either tenant" $? \
    "/users is left out: the operator calls POST /users and GET /users/status directly on the service"
  local rt
  for rt in "${T1}" "${T2}"; do
    printf '$ %s\n' "routes_json ${rt} | jq '<any Exact, PathPrefix or regex rule matching /users or /users/status>'" >>"${EV}"
    routes_json "${rt}" | jq -e "${JQ_ROUTES_NO_USERS}" >/dev/null
    check "observability 52" "tenant-${rt}: no HTTPRoute rule matches /users or /users/status (operator-only paths)" $?
  done
  note "## gateway metrics with the tenant label from envoy-proxy-podmonitor.yaml (supporting)"
  res="$(cmd "promq 'sum by (tenant) (envoy_cluster_upstream_rq_total{tenant=~\"${T1}|${T2}\"})' | jq -r '.data.result[]|\"\\(.metric.tenant) \\(.value[1])\"'")"
  grep -q "^${T1} " <<<"${res}"
  check "observability 52" "Envoy upstream request counters carry tenant=${T1} (derived from httproute/tenant-${T1}/...)" $?

  note "## observability 53: Tempo traces whose gateway span (${GATEWAY_SVC}) is the parent of a ${T1} service span"
  local q ids id trace found
  for s in $(printf '%s\n' "${ROUTE_CASES[@]}" "${VIDEO_CASES[@]}" | awk '{print $3}' | sort -u); do
    q="$(jq -rn --arg q "{ resource.tenant = \"${T1}\" && resource.service.name = \"${s}\" }" '$q|@uri')"
    found=""
    printf '$ %s\n' "tempo 'api/search?q={ resource.tenant = \"${T1}\" && resource.service.name = \"${s}\" }&limit=50&start=<now-1h>&end=<now>' then tempo api/traces/<id>" >>"${EV}"
    local end=$((SECONDS + 120))
    while [[ -z "${found}" ]] && ((SECONDS < end)); do
      ids="$(tempo "api/search?q=${q}&limit=50&start=$(($(date +%s) - 3600))&end=$(date +%s)" 2>/dev/null | jq -r '.traces[]?.traceID')"
      for id in ${ids}; do
        trace="$(tempo "api/traces/${id}" 2>/dev/null)" || continue
        found="$(gateway_parent_link "${s}" "${T1}" <<<"${trace}")"
        [[ -n "${found}" ]] && { note "  trace ${id}: ${found}"; break; }
      done
      [[ -n "${found}" ]] || sleep 5
    done
    [[ -n "${found}" ]]
    check "observability 53" "Tempo has a ${T1} trace through the gateway into ${s}" $?
  done
  return 0
}

group_idempotency() {
  ev_open 45-idempotency.txt "Idempotency: quiet period and operator restart (idempotency 60, 61)"
  ensure_ready "${T1}" "${T2}" || { check "setup" "both Tenants Ready" 1; return 0; }
  load_blueprints
  local before now t_start changed="" restarted
  before="$(for t in "${T1}" "${T2}"; do snapshot "${t}"; done)"
  note "## snapshot before the quiet period ($(wc -l <<<"${before}") lines)"
  note "${before}"
  note "## idempotency 60: ${QUIET_SECONDS}s quiet period, re-snapshot every 15s"
  t_start="$(date -u +%FT%TZ)"
  local end=$((SECONDS + QUIET_SECONDS))
  while ((SECONDS < end)); do
    sleep 15
    now="$(for t in "${T1}" "${T2}"; do snapshot "${t}"; done)"
    if [[ "${now}" != "${before}" ]]; then changed="after $((QUIET_SECONDS - end + SECONDS))s"; break; fi
  done
  note "\$ diff <(snapshot before) <(snapshot after)"
  diff <(echo "${before}") <(echo "${now:-${before}}") | tee -a "${EV}"
  [[ -z "${changed}" ]]
  check "idempotency 60" "no resourceVersion or lastTransitionTime changed during ${QUIET_SECONDS}s" $? "${changed:-unchanged}"
  printf '$ %s\n' "k -n ${OP_NS} logs -l ${OP_SELECTOR} --all-containers --tail=-1 --since-time=${t_start} | grep -ciE 'created child|pruned child|deleted ingress object|status changed'" >>"${EV}"
  local logs writes W_DESC='"created child", "pruned child", "deleted ingress object", "status changed"'
  logs="$(operator_logs --since-time="${t_start}" 2>&1)"
  writes="$(grep -ciE 'created child|pruned child|deleted ingress object|status changed' <<<"${logs}")"
  note "  operator log lines in the window: $(grep -c . <<<"${logs}"), write lines (${W_DESC}): ${writes}"
  grep -iE 'created child|pruned child|deleted ingress object|status changed' <<<"${logs}" | head -20 | tee -a "${EV}"
  [[ "${writes}" -eq 0 ]]
  check "idempotency 60" "the operator logs show no writes during the quiet period" $?

  note "## idempotency 61: restart the tenant operator on settled Tenants"
  before="$(for t in "${T1}" "${T2}"; do snapshot "${t}"; done)"
  restart_operator
  restarted=$?
  changed=""
  end=$((SECONDS + RESTART_SETTLE))
  while ((SECONDS < end)); do
    sleep 10
    now="$(for t in "${T1}" "${T2}"; do snapshot "${t}"; done)"
    [[ "${now}" != "${before}" ]] && { changed=yes; break; }
  done
  now="$(for t in "${T1}" "${T2}"; do snapshot "${t}"; done)"
  [[ "${now}" == "${before}" ]] || changed=yes
  note "\$ diff <(snapshot before) <(snapshot after restart)"
  diff <(echo "${before}") <(echo "${now}") | tee -a "${EV}"
  [[ -z "${changed}" && "${restarted}" -eq 0 ]]
  check "idempotency 61" "another pod leads, and no resourceVersion changed in the ${RESTART_SETTLE}s after the operator restart" $?
  return 0
}

group_isolation() {
  ev_open 46-isolation.txt "Tenant isolation (isolation 65)"
  ensure_ready "${T1}" "${T2}" || { check "setup" "both Tenants Ready" 1; return 0; }
  note "PROBE_PY (run with python3 -c, argv host port mode):"
  note "${PROBE_PY}"
  local from to out
  for pair in "${T1} ${T2}" "${T2} ${T1}"; do
    read -r from to <<<"${pair}"
    out="$(cmd "k -n tenant-${from} exec deploy/workspace -- python3 -c \"\$PROBE_PY\" auth.tenant-${from}.svc.cluster.local 8443 tcp")"
    [[ "${out}" == *TCP_CONNECTED* ]]
    check "isolation 65" "control: tenant-${from} reaches its own auth:8443" $? "${out##*$'\n'}"
    out="$(cmd "k -n tenant-${from} exec deploy/workspace -- python3 -c \"\$PROBE_PY\" auth.tenant-${to}.svc.cluster.local 8443 tcp")"
    [[ "${out}" == *TCP_TIMEOUT* ]]
    check "isolation 65" "tenant-${from} to auth.tenant-${to}:8443 times out" $? "${out##*$'\n'}"
    out="$(cmd "k -n tenant-${from} get networkpolicies -o json | jq '[..|strings|select(test(\"tenant-${to}|^${to}\$\"))]|length'")"
    [[ "${out##*$'\n'}" == 0 ]]
    check "isolation 65" "no NetworkPolicy in tenant-${from} names ${to}" $?
  done
  cmd "k -n tenant-${T1} get networkpolicies"
  return 0
}

group_plan() {
  ev_open 47-plan-update.txt "Plan update free to subscription (plan 54)"
  ensure_ready "${T1}" || { check "setup" "Tenant ${T1} Ready" 1; return 0; }
  ensure_video "${T1}" on
  load_blueprints
  local ns="tenant-${T1}" bp golden want got
  note "## before"
  cmd "k get extendednamespace ${T1} -o jsonpath='{.spec.plan}{\"\\n\"}'"
  cmd "k get namespace ${ns} -o jsonpath='{.metadata.labels}{\"\\n\"}'"
  cmd "k -n ${ns} get resourcequota tenant-quota -o jsonpath='{.spec.hard}{\"\\n\"}'"
  cmd "k -n ${ns} get limitrange tenant-limits -o jsonpath='{.spec.limits}{\"\\n\"}'"
  for bp in $(printf '%s\n' "${!BP_RESOURCE[@]}" | sort); do
    child_json "${T1}" "${bp}" >/dev/null && cmd "k -n ${ns} get ${BP_RESOURCE[${bp}]} ${bp} -o jsonpath='{.spec}{\"\\n\"}'"
  done
  PHASES=""
  cmd "k patch tenant ${T1} --type=merge -p '{\"spec\":{\"plan\":\"subscription\"}}'"
  wait_until 120 "ExtendedNamespace ${T1} plan subscription" \
    track bash -c "[[ \"\$(kubectl --context ${CONTEXT} get extendednamespace ${T1} -o jsonpath='{.spec.plan}')\" == subscription ]]"
  check "plan 54" "ExtendedNamespace ${T1} has spec.plan: subscription" $?
  wait_until "${READY_TIMEOUT}" "Tenant ${T1} Ready on subscription" track tenant_ready "${T1}"
  check "plan 54" "Tenant ${T1} returns to TenantReady=True" $?
  phases_check "plan 54"
  note "## after"
  got="$(cmd "k get namespace ${ns} -o jsonpath='{.metadata.labels.tlm\\.quantaspace\\.com/plan}'")"
  [[ "${got##*$'\n'}" == subscription ]]
  check "plan 54" "namespace label tlm.quantaspace.com/plan=subscription" $?
  got="$(cmd "k -n ${ns} get resourcequota tenant-quota -o json | jq -cS '.spec.hard'")"
  want='{"limits.cpu":"6","limits.memory":"8Gi","persistentvolumeclaims":"3","pods":"30","requests.cpu":"2","requests.memory":"4Gi","requests.storage":"10Gi","services.loadbalancers":"0","services.nodeports":"0"}'
  [[ "${got##*$'\n'}" == "${want}" ]]
  check "plan 54" "ResourceQuota matches the subscription plan" $? "want ${want}"
  got="$(cmd "k -n ${ns} get limitrange tenant-limits -o json | jq -cS '.spec.limits[0]|{default,defaultRequest,max}'")"
  want='{"default":{"cpu":"500m","memory":"256Mi"},"defaultRequest":{"cpu":"50m","memory":"64Mi"},"max":{"cpu":"1","memory":"1Gi"}}'
  [[ "${got##*$'\n'}" == "${want}" ]]
  check "plan 54" "LimitRange matches the subscription plan" $? "want ${want}"
  note "## child specs against the nexus goldens (<bp>-subscription-video.yaml, tenantName ${T1}, maxParticipants 80)"
  for bp in $(printf '%s\n' "${!BP_RESOURCE[@]}" | sort); do
    golden="${NEXUS_DIR}/tests/blueprints/golden/${bp}-subscription-video.yaml"
    [[ -f "${golden}" ]] || continue
    want="$(python3 -I -c 'import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))' "${golden}" |
      jq -cS --arg t "${T1}" '.tenantName=$t|if has("maxParticipants") then .maxParticipants=80 else . end')"
    got="$(cmd "k -n ${ns} get ${BP_RESOURCE[${bp}]} ${bp} -o json | jq -cS .spec")"
    [[ "${got##*$'\n'}" == "${want}" ]]
    check "plan 54" "${bp} spec equals the subscription golden" $? "want ${want}"
  done
  return 0
}

group_catalog() {
  ev_open 48-catalog-reactions.txt "Blueprint and feature changes reach every Tenant, without disrupting traffic (catalog 55, 56, 57, 72)"
  ensure_ready "${T1}" "${T2}" || { check "setup" "both Tenants Ready" 1; return 0; }
  ensure_video "${T1}" on
  extract_ca
  load_blueprints
  local res="${BP_RESOURCE[notification]:-}" t lit="mail.e2e.example.test"
  [[ -n "${res}" ]] || { check "setup" "notification blueprint present" 1; return 0; }

  note "## catalog 55: delete the notification blueprint, then re-apply it"
  PHASES=""
  cmd "k delete serviceblueprint notification"
  for t in "${T1}" "${T2}"; do
    wait_until 300 "notification gone from ${t}" track bash -c "
      [[ -z \"\$(kubectl --context ${CONTEXT} -n tenant-${t} get ${res} -o name)\" ]] &&
      kubectl --context ${CONTEXT} get tenant ${t} -o json | jq -e '([.status.conditions[]?|select(.type==\"NotificationServiceReady\")]|length==0) and ([.status.services[]?|select(.name==\"notification\")]|length==0)' >/dev/null &&
      kubectl --context ${CONTEXT} get extendednamespace ${t} -o json | jq -e '(.spec.services|index(\"notification\"))==null' >/dev/null"
    check "catalog 55" "${t}: NotificationService, its condition, its services[] entry and its ENS entry are gone" $?
    cmd "k -n tenant-${t} get ${res}; k get tenant ${t} -o jsonpath='{.status.conditions[*].type}{\"\\n\"}'; k get extendednamespace ${t} -o jsonpath='{.spec.services}{\"\\n\"}'"
  done
  cmd "k apply --server-side --field-manager=tlm-e2e -f ${NEXUS_DIR}/blueprints/notification.yaml"
  for t in "${T1}" "${T2}"; do
    wait_until 300 "notification back on ${t}" track bash -c "
      kubectl --context ${CONTEXT} -n tenant-${t} get ${res} notification >/dev/null &&
      kubectl --context ${CONTEXT} get extendednamespace ${t} -o json | jq -e '(.spec.services|index(\"notification\"))!=null' >/dev/null"
    wait_until "${READY_TIMEOUT}" "Tenant ${t} Ready" track tenant_ready "${t}"
    tenant_json "${t}" | jq -e '([.status.conditions[]|select(.type=="NotificationServiceReady" and .status=="True")]|length==1) and ([.status.services[]|select(.name=="notification")]|length==1)' >/dev/null
    check "catalog 55" "${t}: NotificationService, NotificationServiceReady=True and its services[] entry are back" $?
  done
  phases_check "catalog 55"

  note "## catalog 56: disabling video-calls removes its HTTPRoute, rules and BackendTLSPolicy"
  local probe_file="${TMP}/prober.txt" n_total n_bad n_503 san_before san_after moved
  ensure_video "${T1}" on
  cmd "route_rules_table ${T1}"
  cmd "k patch tenant ${T1} --type=merge --patch-file hack/e2e/patch-video-off.yaml"
  wait_until 300 "the video-calls route and policy gone" video_ingress_gone "${T1}"
  check "catalog 56" "disabled: no HTTPRoute, route rule or BackendTLSPolicy for video-calls" $?
  cmd "route_rules_table ${T1}"
  wait_until 90 "POST /rooms to give 404" gw_is "${T1}" POST /rooms 404
  expect_envoy_404 "catalog 56" "${T1}" POST /rooms
  wait_until "${READY_TIMEOUT}" "Tenant ${T1} Ready without video" tenant_ready "${T1}"

  note "## catalog 72: enable then disable video-calls on Ready ${T1} (plan $(tenant_json "${T1}" | jq -r .spec.plan)) under live traffic"
  printf '$ %s\n' "san_failures ${T1}   # envoy_cluster_ssl_fail_verify_san per httproute/tenant-${T1}/ cluster, summed over the proxy pods" >>"${EV}"
  san_before="$(san_failures "${T1}")"
  note "${san_before}"
  printf '$ %s\n' "(in a subshell, every 0.5s until Ready again) curl POST https://${T1}.${ROOT_DOMAIN}/login and GET https://${T1}.${ROOT_DOMAIN}/members" >>"${EV}"
  start_prober "${T1}" "${probe_file}"
  cmd "k patch tenant ${T1} --type=merge --patch-file hack/e2e/patch-video-on.yaml"
  wait_until "${READY_TIMEOUT}" "Tenant ${T1} Ready with video" tenant_ready "${T1}"
  route_has_backend "${T1}" video-calls && btp_exists "${T1}" video-calls
  check "catalog 56" "re-enabled: the video-calls HTTPRoute, its rules and its BackendTLSPolicy are back" $?
  cmd "route_rules_table ${T1}"
  expect_answer_stable "catalog 56" "${T1}" POST /rooms video-calls
  cmd "k patch tenant ${T1} --type=merge --patch-file hack/e2e/patch-video-off.yaml"
  wait_until 300 "the video-calls route and policy gone" video_ingress_gone "${T1}"
  wait_until "${READY_TIMEOUT}" "Tenant ${T1} Ready without video" tenant_ready "${T1}"
  stop_prober
  n_total="$(grep -c . "${probe_file}")"
  n_bad="$(grep -vcE 'want=([^ ]+) got=\1$' "${probe_file}")"
  n_503="$(grep -c 'got=503/' "${probe_file}")"
  note "  live traffic during the change: ${n_total} requests, ${n_bad} wrong answers, ${n_503} of them 503"
  grep -vE 'want=([^ ]+) got=\1$' "${probe_file}" | head -20 | tee -a "${EV}"
  [[ "${n_total}" -gt 0 && "${n_bad}" -eq 0 ]]
  check "catalog 72" "every /login and /members answer during enable and disable was route_want's ($(route_want POST /login auth), $(route_want GET /members workspace); zero 503s)" $?
  printf '$ %s\n' "san_failures ${T1}" >>"${EV}"
  san_after="$(san_failures "${T1}")"
  note "${san_after}"
  # A cluster that exists after the change must have the same count as before (0 for a new one).
  moved="$(join -a 2 -e 0 -o 0,1.2,2.2 <(echo "${san_before}") <(echo "${san_after}") | awk 'NF == 3 && $2 != $3')"
  [[ -n "${san_after}" && -z "${moved}" ]]
  check "catalog 72" "envoy_cluster_ssl_fail_verify_san did not move for any httproute/tenant-${T1}/ cluster" $? "${moved//$'\n'/; }"
  note "  video-calls stays disabled on ${T1} from here on."

  note "## catalog 57: a literal added to notification's valueMapping reaches every Tenant's CR"
  PHASES=""
  cmd "k patch serviceblueprint notification --type=json -p '[{\"op\":\"add\",\"path\":\"/spec/valueMapping/smtp.host\",\"value\":\"${lit}\"}]'"
  for t in "${T1}" "${T2}"; do
    wait_until 120 "${t} NotificationService smtp.host=${lit}" track bash -c \
      "[[ \"\$(kubectl --context ${CONTEXT} -n tenant-${t} get ${res} notification -o jsonpath='{.spec.smtp.host}')\" == ${lit} ]]"
    check "catalog 57" "${t}: NotificationService spec.smtp.host is ${lit}" $?
    cmd "k -n tenant-${t} get ${res} notification -o jsonpath='{.spec}{\"\\n\"}'"
  done
  cmd "k patch serviceblueprint notification --type=json -p '[{\"op\":\"remove\",\"path\":\"/spec/valueMapping/smtp.host\"}]'"
  for t in "${T1}" "${T2}"; do
    wait_until 120 "${t} smtp.host removed" track bash -c \
      "[[ -z \"\$(kubectl --context ${CONTEXT} -n tenant-${t} get ${res} notification -o jsonpath='{.spec.smtp.host}')\" ]]"
    check "catalog 57" "${t}: removing the literal removes it from the CR (SSA owns the field)" $?
    wait_until "${READY_TIMEOUT}" "Tenant ${t} Ready" track tenant_ready "${t}"
  done
  phases_check "catalog 57"
  return 0
}

group_drift() {
  ev_open 49-drift.txt "Drift correction (drift 58)"
  ensure_ready "${T1}" || { check "setup" "Tenant ${T1} Ready" 1; return 0; }
  load_blueprints
  local ns="tenant-${T1}" res uid want
  res="${BP_RESOURCE[notification]}"
  uid="$(child_json "${T1}" notification | jq -r .metadata.uid)"
  cmd "k -n ${ns} delete ${res} notification --wait=false"
  wait_until 300 "NotificationService recreated with a new uid" bash -c \
    "u=\$(kubectl --context ${CONTEXT} -n ${ns} get ${res} notification -o jsonpath='{.metadata.uid}' 2>/dev/null); [[ -n \"\$u\" && \"\$u\" != ${uid} ]]"
  check "drift 58" "a hand-deleted NotificationService is recreated" $? "old uid ${uid}"
  cmd "k -n ${ns} get ${res} notification -o jsonpath='{.metadata.uid} {.metadata.creationTimestamp}{\"\\n\"}'"
  wait_until "${READY_TIMEOUT}" "Tenant ${T1} Ready" tenant_ready "${T1}"

  res="${BP_RESOURCE[workspace]}"
  want="$(child_json "${T1}" workspace | jq -r .spec.replicaCount)"
  cmd "k -n ${ns} patch ${res} workspace --type=merge -p '{\"spec\":{\"replicaCount\":$((want + 1))}}'"
  wait_until 120 "replicaCount back to ${want}" bash -c \
    "[[ \"\$(kubectl --context ${CONTEXT} -n ${ns} get ${res} workspace -o jsonpath='{.spec.replicaCount}')\" == ${want} ]]"
  local ok=$?
  check "drift 58" "a hand edit of WorkspaceService replicaCount ($((want + 1))) is reverted to ${want}" "${ok}"
  cmd "k -n ${ns} get ${res} workspace -o jsonpath='{.spec.replicaCount}{\"\\n\"}'"
  wait_until "${READY_TIMEOUT}" "Tenant ${T1} Ready" tenant_ready "${T1}"
  return 0
}

# testblueprints 18 and 29 with the hack/e2e test blueprints, on the free Tenant T2. Every test blueprint is removed again.
group_testblueprints() {
  ev_open 50-test-blueprints.txt "Eligibility, tenantSelector, unknown target kind and dependsOn cycle with test blueprints (testblueprints 18, 29, 30)"
  ensure_ready "${T2}" || { check "setup" "Tenant ${T2} Ready" 1; return 0; }
  local c_sub=E2eSubscriptionOnlyServiceReady c_sel=E2eSelectedServiceReady out r0 r1
  has_cond() { tenant_json "$1" | jq -e --arg c "$2" '[.status.conditions[]?|select(.type==$c)]|length==1' >/dev/null; }
  no_cond() { ! has_cond "$@"; }
  local r_tb
  r_tb="$(operator_restarts)"
  note "## testblueprints 18"
  (cd "${ROOT}" && cmd "k apply --server-side --field-manager=tlm-e2e -f hack/e2e/blueprint-subscription-only.yaml -f hack/e2e/blueprint-tenant-selector.yaml")
  note "  watching ${T2} for 30s: neither test blueprint may produce a condition"
  local end=$((SECONDS + 30)) appeared=""
  while ((SECONDS < end)); do
    has_cond "${T2}" "${c_sub}" && appeared="${c_sub}"
    has_cond "${T2}" "${c_sel}" && appeared="${c_sel}"
    [[ -n "${appeared}" ]] && break
    sleep "${POLL}"
  done
  [[ -z "${appeared}" ]]
  check "testblueprints 18" "free ${T2} without the label: no condition for e2e-subscription-only or e2e-selected" $? "${appeared}"
  cmd "k label tenant ${T2} e2e.tlm.quantaspace.com/selected=true"
  wait_until 120 "${c_sel} on ${T2}" has_cond "${T2}" "${c_sel}"
  check "testblueprints 18" "with the label, e2e-selected applies (${c_sel} present)" $?
  cmd "k get tenant ${T2} -o json | jq -c '.status.conditions[]|select(.type==\"${c_sel}\" or .type==\"${c_sub}\")|{type,status,reason,message}'"
  wait_until 60 "${c_sel} to report TargetKindNotServed" bash -c "kubectl --context ${CONTEXT} get tenant ${T2} -o json |
    jq -e '[.status.conditions[]|select(.type==\"${c_sel}\" and .status==\"False\" and .reason==\"TargetKindNotServed\" and (.message|contains(\"E2eWidget\")))]|length==1' >/dev/null"
  check "testblueprints 30" "e2e-selected (target kind E2eWidget has no CRD): ${c_sel}=False, reason TargetKindNotServed, message names E2eWidget" $?
  tenant_json "${T2}" | jq -e --arg c "${c_sel}" '[.status.conditions[]|select((.type|endswith("ServiceReady")) and .type!=$c and .status!="True")]|length==0' >/dev/null
  check "testblueprints 30" "every other <Blueprint>ServiceReady on ${T2} stays True while the unknown kind is reported" $?
  [[ "$(operator_restarts)" == "${r_tb}" ]]
  check "testblueprints 30" "the operator pod did not restart" $?
  out="$(cmd "k get extendednamespace ${T2} -o jsonpath='{.spec.services}'")"
  [[ "${out}" == *e2e-selected* && "${out}" != *e2e-subscription-only* ]]
  check "testblueprints 18" "ENS spec.services lists e2e-selected and not e2e-subscription-only" $?
  no_cond "${T2}" "${c_sub}"
  check "testblueprints 18" "the subscription-only blueprint still has no condition on free ${T2}" $?
  cmd "k label tenant ${T2} e2e.tlm.quantaspace.com/selected-"
  wait_until 120 "${c_sel} removed" no_cond "${T2}" "${c_sel}"
  check "testblueprints 18" "removing the label removes ${c_sel}" $?
  cmd "k delete serviceblueprint e2e-subscription-only e2e-selected"
  wait_until "${READY_TIMEOUT}" "Tenant ${T2} Ready" tenant_ready "${T2}"

  note "## testblueprints 29"
  r0="$(operator_restarts)"
  (cd "${ROOT}" && cmd "k apply --server-side --field-manager=tlm-e2e -f hack/e2e/blueprint-cycle.yaml")
  cycle_reported() {
    tenant_json "${T2}" | jq -e '[.status.conditions[]|select((.type=="E2eCycleAServiceReady" or .type=="E2eCycleBServiceReady")
      and .status=="False" and .reason=="DependencyCycle" and (.message|contains("e2e-cycle-a") and contains("e2e-cycle-b")))]|length==2' >/dev/null
  }
  wait_until 120 "DependencyCycle on both members" cycle_reported
  check "testblueprints 29" "both cycle members show False/DependencyCycle naming both blueprints" $?
  cmd "k get tenant ${T2} -o json | jq -c '.status.conditions[]|select(.type|test(\"E2eCycle|TenantReady\"))|{type,status,reason,message}'"
  [[ "$(cond "${T2}" TenantReady status)" == False ]]
  check "testblueprints 29" "TenantReady is False while the cycle exists" $?
  note "  watching the operator pod's restartCount for 60s"
  end=$((SECONDS + 60))
  while ((SECONDS < end)); do sleep 10; [[ "$(operator_restarts)" == "${r0}" ]] || break; done
  r1="$(operator_restarts)"
  [[ "${r1}" == "${r0}" ]]
  check "testblueprints 29" "the operator pod's restartCount did not change" $? "${r0} -> ${r1}"
  printf '$ %s\n' "k -n ${OP_NS} logs -l ${OP_SELECTOR} --all-containers --tail=-1 --since=90s | grep -i cycle | tail -20" >>"${EV}"
  operator_logs --since=90s 2>&1 | grep -i cycle | tail -20 | tee -a "${EV}"
  note "  cycle log lines in the last 90s: $(operator_logs --since=90s 2>&1 | grep -ci cycle) (backoff keeps this small; a hot loop gives thousands)"
  cmd "k delete serviceblueprint e2e-cycle-a e2e-cycle-b"
  wait_until "${READY_TIMEOUT}" "Tenant ${T2} recovers to Ready" tenant_ready "${T2}"
  check "testblueprints 29" "removing the cycle lets ${T2} recover to TenantReady=True" $?
  return 0
}

group_deletion() {
  ev_open 51-deletion.txt "Deletion by owner references (deletion 62, 63, 64)"
  ensure_ready "${T1}" "${T2}" || { check "setup" "both Tenants Ready" 1; return 0; }
  load_blueprints
  local t out inv_before snap1 t0
  for t in "${T1}" "${T2}"; do
    out="$(quiet "k get tenant ${t} -o json | jq -c '.metadata.finalizers // []'")"
    note "  ${out}"
    [[ "${out}" == '["tlm.quantaspace.com/cleanup"]' ]]
    check "deletion 62" "Tenant ${t} has exactly one finalizer, the operator's tlm.quantaspace.com/cleanup" $? "${out}"
  done
  inv_before="$(inventory "${T2}")"
  snap1="$(snapshot "${T1}")"
  note "## deletion 63: delete Tenant ${T2}"
  cmd "k get extendednamespace ${T2}; k -n tenant-${T2} get httproutes,backendtlspolicies,deploy,sts"
  t0=${SECONDS}
  cmd "k delete tenant ${T2} --wait=false"
  cmd "k wait --for=delete extendednamespace/${T2} --timeout=300s"
  cmd "k wait --for=delete namespace/tenant-${T2} --timeout=$((300 - (SECONDS - t0)))s"
  local rc=$?
  note "  ${T2} cleaned up in $((SECONDS - t0))s"
  [[ "${rc}" -eq 0 && $((SECONDS - t0)) -le 300 ]] && absent namespace "tenant-${T2}"
  check "deletion 63" "ExtendedNamespace ${T2} and namespace tenant-${T2} are gone within 300s" $?
  out="$(cmd "k get namespaces,extendednamespaces --no-headers 2>&1 | grep -E 'Terminating|${T2}' || true")"
  [[ -z "$(grep -vE '^\$ ' <<<"${out}")" ]]
  check "deletion 63" "nothing of ${T2} is left or stuck in Terminating" $?

  note "## deletion 64: ${T1} is untouched and Ready"
  [[ "$(snapshot "${T1}")" == "${snap1}" ]] && tenant_ready "${T1}"
  check "deletion 64" "${T1}'s resourceVersions are unchanged and it is still Ready" $?

  ev_open 52-restart-mid-provisioning.txt "Recreate the deleted Tenant, restarting the operator mid-provisioning (deletion 59, 64)"
  cmd "k wait --for=delete tenant/${T2} --timeout=60s"   # the finalizer goes after the namespace: recreate only once it is gone
  (cd "${ROOT}" && apply_tenant hack/e2e/tenant-bravo.yaml)
  wait_until 300 "NamespaceReady on ${T2}" bash -c "kubectl --context ${CONTEXT} get tenant ${T2} -o json | jq -e '[.status.conditions[]?|select(.type==\"NamespaceReady\" and .status==\"True\")]|length==1' >/dev/null"
  if tenant_ready "${T2}"; then
    check "deletion 59" "the restart happens mid-provisioning (Tenant not yet Ready)" 1 "the Tenant was already Ready"
  else
    check "deletion 59" "the restart happens mid-provisioning (Tenant not yet Ready)" 0 "$(tenant_json "${T2}" | jq -r '[.status.conditions[]|select(.status=="True")|.type]|join(",")') True so far"
  fi
  save_operator_log
  cmd "k -n ${OP_NS} delete pod -l ${OP_SELECTOR} --wait=true"
  wait_until 180 "the tenant operator Available" operator_available
  wait_until 120 "a new operator pod to lead" operator_settled
  wait_until "${READY_TIMEOUT}" "Tenant ${T2} Ready again" tenant_ready "${T2}"
  check "deletion 64" "the recreated Tenant ${T2} provisions to Ready" $?
  local inv_after
  inv_after="$(inventory "${T2}")"
  note "\$ diff <(inventory before deletion) <(inventory after recreate and restart)"
  diff <(echo "${inv_before}") <(echo "${inv_after}") | tee -a "${EV}"
  [[ "${inv_before}" == "${inv_after}" ]]
  local ok=$?
  check "deletion 59" "same objects and specs as the first provisioning, no duplicates ($(wc -l <<<"${inv_after}") objects)" "${ok}"
  out="$(k get extendednamespace -l "tlm.quantaspace.com/tenant=${T2}" -o name | wc -l)"
  [[ "${out}" -eq 1 ]]
  check "deletion 59" "exactly one ExtendedNamespace for ${T2}" $? "${out}"
  return 0
}

# ---------------------------------------------------------------------------------------------------
# Summary

# log 8: the tenant operator's log over the whole run, saved as 53-operator.log next to the evidence.
operator_log_report() {
  ev_open 53-operator-log.txt "Tenant operator log over the run (log 8)"
  save_operator_log
  local raw="${EVIDENCE_DIR}/53-operator.log" n not_json no_tenant spec hits
  cp "${OPLOG}" "${raw}" 2>/dev/null || : >"${raw}"
  n="$(grep -c . "${raw}")"
  note "collected ${n} lines from pods: ${SAVED_PODS} (since ${RUN_START_TS}) into 53-operator.log"
  printf '$ %s\n' "jq -R '. as \$l | try (fromjson|empty) catch \$l' 53-operator.log | wc -l   # lines that are not JSON" >>"${EV}"
  not_json="$(jq -R -r '. as $l | try (fromjson|empty) catch $l' "${raw}" | grep -c .)"
  note "  ${not_json}"
  [[ "${n}" -gt 0 && "${not_json}" -eq 0 ]]
  check "log 8" "every operator log line is structured JSON (${n} lines)" $? "${not_json} unstructured; see 53-operator.log"
  printf '$ %s\n' "jq -R -c 'fromjson? | select(has(\"reconcileID\") and ((.tenant // \"\") == \"\")) | {ts, msg}' 53-operator.log" >>"${EV}"
  no_tenant="$(jq -R -c 'fromjson? | select(has("reconcileID") and ((.tenant // "") == "")) | {ts, msg}' "${raw}")"
  head -20 <<<"${no_tenant}" | tee -a "${EV}"
  note "  reconcile lines: $(jq -R -c 'fromjson? | select(has("reconcileID"))' "${raw}" | grep -c .), without a tenant field: $(grep -c . <<<"${no_tenant}")"
  [[ -z "${no_tenant}" ]]
  check "log 8" "every reconcile line (one with a reconcileID) carries tenant" $?
  printf '$ %s\n' "grep -ciE 'password|token|BEGIN .*PRIVATE' 53-operator.log" >>"${EV}"
  hits="$(grep -ciE 'password|token|BEGIN .*PRIVATE' "${raw}")"
  note "  ${hits}"
  [[ "${hits}" -eq 0 ]]
  check "log 8" "the password, token and private key grep over the full log finds nothing" $?
  # Spec values and manifest text: YAML or JSON object keys from a child spec, a release manifest, or a Kind line.
  printf '$ %s\n' "grep -nE '\"spec\":|apiVersion:|^---\$|kind: [A-Z]|replicaCount|maxParticipants|podDisruptionBudget|autoscaling|existingSecret|tenantName' 53-operator.log | cut -d: -f1" >>"${EV}"
  spec="$(grep -nE '"spec":|apiVersion:|^---$|kind: [A-Z]|replicaCount|maxParticipants|podDisruptionBudget|autoscaling|existingSecret|tenantName' "${raw}" | cut -d: -f1 | tr '\n' ' ')"
  note "  lines: ${spec:-none}"
  [[ -z "${spec}" ]]
  check "log 8" "the log holds no spec values or manifest text" $?
  printf '$ %s\n' "secret_scan 53-operator.log   # file:line of secret-looking content, never the line" >>"${EV}"
  hits="$(secret_scan "${raw}" | tr '\n' ' ')"
  note "  ${hits:-none}"
  [[ -z "${hits}" ]]
  check "log 8" "the secret pattern scan finds nothing in the log" $?
}

summary() {
  ev_open 69-e2e-summary.txt "tenant-e2e summary"
  local f hits total_p=0 total_f=0
  printf '$ %s\n' "secret_scan \$(evidence_files)   # [4-8]?-*.txt (the e2e's own files), 53-operator.log, 65-httproute.*, all but this summary; file:line only" >>"${EV}"
  hits="$(cd "${EVIDENCE_DIR}" && secret_scan $(evidence_files) | tr '\n' ' ')"
  note "  ${hits:-none}"
  [[ -z "${hits}" ]]
  check "hygiene" "no secret-looking content (private key, password, token, credential URI, JWT, long key=value run) in any evidence file the e2e writes (40 to 89)" $?
  printf '$ %s\n' "pii_scan \$(evidence_files)   # any email address or admin name; file:line only" >>"${EV}"
  hits="$(cd "${EVIDENCE_DIR}" && pii_scan $(evidence_files) | tr '\n' ' ')"
  note "  ${hits:-none}"
  [[ -z "${hits}" ]]
  check "hygiene" "no email address or admin name (${PII_NAMES}) in any evidence file the e2e writes (40 to 89)" $?
  bs_summary_checks
  note ""
  note "file | PASS | FAIL"
  for f in "${FILES[@]}"; do
    note "${f} | ${FILE_PASS[${f}]} | ${FILE_FAIL[${f}]}"
    total_p=$((total_p + FILE_PASS[${f}]))
    total_f=$((total_f + FILE_FAIL[${f}]))
  done
  note "TOTAL ${total_p} PASS, ${total_f} FAIL, runtime $((SECONDS - START))s"
  [[ "${total_f}" -eq 0 ]]
}

# self_test: offline tests of the helpers whose bugs would make a check pass wrongly. No cluster needed.
# Run with: hack/tenant-e2e.sh --self-test
self_test() {
  local fails=0 n=0 h="${TMP}/st-headers" saved_curl_code saved_curl_header
  t() { # t <description> <expected: pass|fail> <command ...>
    local desc="$1" want="$2" got=fail
    shift 2
    n=$((n + 1))
    "$@" >/dev/null 2>&1 && got=pass
    if [[ "${got}" == "${want}" ]]; then echo "ok   ${n}: ${desc}: ${want}"; else echo "FAIL ${n}: ${desc}: want ${want}, got ${got}"; fails=$((fails + 1)); fi
  }
  printf 'HTTP/2 400\r\ncontent-type: application/json\r\nx-nexus-service: auth\r\nx-envoy-upstream-service-time: 3\r\n' >"${h}.up"
  printf 'HTTP/2 503\r\ncontent-type: text/plain\r\n' >"${h}.local"
  printf 'HTTP/2 503\r\ncontent-type: application/json\r\nX-Nexus-Service: messaging\r\n' >"${h}.svc503"
  printf 'HTTP/2 501\r\ncontent-type: application/json\r\n' >"${h}.501"
  : >"${h}.empty"
  t "answer_is envoy5xx on a forwarded 503" fail answer_is envoy5xx 503 "${h}.up"
  t "answer_is envoy5xx on Envoy's own 503" pass answer_is envoy5xx 503 "${h}.local"
  t "answer_is envoy5xx on Envoy's own 502" pass answer_is envoy5xx 502 "${h}.empty"
  t "answer_is envoy5xx on a 501 without the service header (no longer special)" pass answer_is envoy5xx 501 "${h}.501"
  t "answer_is envoy5xx on a service's own 503 (X-Nexus-Service, no upstream time)" fail answer_is envoy5xx 503 "${h}.svc503"
  t "answer_is envoy5xx on curl failure (000)" fail answer_is envoy5xx 000 "${h}.empty"
  t "answer_is envoy5xx on a 4xx from Envoy" fail answer_is envoy5xx 404 "${h}.local"
  t "answer_is 400 on 400" pass answer_is 400 400 "${h}.up"
  t "answer_is 400 on 404" fail answer_is 400 404 "${h}.local"

  # gw_is against a stub curl: it writes the headers given in ST_HEADERS to the -D file and prints ST_CODE.
  curl() {
    local a dfile=""
    while [[ $# -gt 0 ]]; do a="$1"; shift; [[ "${a}" == -D ]] && { dfile="$1"; shift; }; done
    [[ -n "${dfile}" ]] && cp "${ST_HEADERS}" "${dfile}"
    printf '%s' "${ST_CODE}"
  }
  ST_CODE=400 ST_HEADERS="${h}.up" t "gw_is envoy5xx while auth answers 400" fail gw_is acme POST /login envoy5xx
  ST_CODE=503 ST_HEADERS="${h}.local" t "gw_is envoy5xx when Envoy answers 503" pass gw_is acme POST /login envoy5xx
  ST_CODE=503 ST_HEADERS="${h}.svc503" t "gw_is envoy5xx when the service itself answers 503" fail gw_is acme POST /login envoy5xx
  ST_CODE=400 ST_HEADERS="${h}.up" t "gw_is 400 while auth answers 400" pass gw_is acme POST /login 400
  ST_CODE=503 ST_HEADERS="${h}.local" t "gw_is 400 when Envoy answers 503" fail gw_is acme POST /login 400
  local POLL=1
  ST_CODE=400 ST_HEADERS="${h}.up" t "wait_until gw_is envoy5xx times out while the answer stays 400 from auth" fail wait_until 2 "x" gw_is acme POST /login envoy5xx
  # gw and gw_answer take the service from the response headers, never from the body.
  printf '%s' '{"error":"unauthorized","service":"messaging"}' >"${h}.body"
  local saved_ev="${EV}"
  EV=/dev/null
  ST_CODE=401 ST_HEADERS="${h}.up" gw acme GET /channels >/dev/null 2>&1
  t "gw: GW_SVC is the X-Nexus-Service header" pass test "${GW_CODE}/${GW_SVC}/${GW_UPSTREAM}" == 401/auth/yes
  ST_CODE=404 ST_HEADERS="${h}.local" gw acme GET /nope >/dev/null 2>&1
  t "gw: Envoy's answer has no service" pass test "${GW_CODE}/${GW_SVC:--}/${GW_UPSTREAM}" == 404/-/no
  EV="${saved_ev}"
  t "gw_answer: code and header service" pass test "$(ST_CODE=400 ST_HEADERS="${h}.up" gw_answer acme POST /login)" == 400/auth
  t "gw_answer: Envoy's 404 gives -" pass test "$(ST_CODE=404 ST_HEADERS="${h}.local" gw_answer acme GET /nope)" == 404/-
  ST_CODE=400 ST_HEADERS="${h}.up" t "gw_correct: POST /login answered 400 by auth" pass gw_correct acme POST /login auth
  ST_CODE=401 ST_HEADERS="${h}.svc503" t "gw_correct: 401 from the wrong service" fail gw_correct acme GET /channels workspace
  unset -f curl

  # check must report FAIL for a non-zero status, and $? must be captured before any substitution.
  EV=/dev/null CUR=st FILE_PASS[st]=0 FILE_FAIL[st]=0
  t "check with status 1" fail check st "x" 1
  t "check with status 0" pass check st "x" 0
  t "FAIL was counted" pass test "${FILE_FAIL[st]}" -eq 1

  printf '%s\n' 'plain line' 'url https://acme.127.0.0.1.nip.io/login' 'sha256 = 5ab1dc530ae9d3f00c6a7a2b1d4a0b3c9e8f7a6b5c4d3e2f1a0b9c8d7e6f5a4b' >"${h}.clean"
  printf '%s\n' 'x' 'DATABASE_URL=postgresql://app:s3cretpass@pg-rw:5432/app' >"${h}.dirty"
  t "secret_scan on clean text" fail test -n "$(secret_scan "${h}.clean")"
  t "secret_scan on a credential URI" pass test -n "$(secret_scan "${h}.dirty")"
  printf '%s\n' 'Set your password: https://acme.127.0.0.1.nip.io/setup?token=abcdef...(43)' >"${h}.link"
  printf '%s\n' 'x' 'password: hunter2hunter2' >"${h}.pw"
  t "secret_scan: a password line whose value is a link" fail test -n "$(secret_scan "${h}.link")"
  t "secret_scan: a password assignment, as file:line" pass test "$(secret_scan "${h}.pw" | sed 's#.*/##')" == st-headers.pw:2
  printf '%s\n' '{"logger":"controller-runtime.certwatcher","msg":"Updated current TLS certificate","cert":"/tmp/k8s-webhook-server/serving-certs/tls.crt","key":"/tmp/k8s-webhook-server/serving-certs/tls.key"}' >"${h}.path"
  printf '%s\n' '{"msg":"x","key":"Zm9vYmFyYmF6cXV4cXV1eHF1dXhxdXV4cXV1eHF1dXg="}' >"${h}.b64"
  t "secret_scan on the certwatcher's key file path" fail test -n "$(secret_scan "${h}.path")"
  t "secret_scan on a base64 key value" pass test -n "$(secret_scan "${h}.b64")"
  # A JSON error code and prose before a status code are not credentials; real password shapes still are.
  printf '%s\n' 'PASS [bootstrap 24] POST /setup with a 5-byte password: 400 {"error":"weak_password"} -- 400 {"error":"weak_password"}' >"${h}.weak"
  printf '%s\n' '{"error":"weak_password"}' 'reason: weak_password' 'password: <5' >"${h}.code"
  t "secret_scan: a PASS line with 400 weak_password" fail test -n "$(secret_scan "${h}.weak")"
  t "secret_scan: weak_password as a JSON error code or reason" fail test -n "$(secret_scan "${h}.code")"
  printf '%s\n' '{"token":"x","password":"Pw3xampleOnlyForTest"}' >"${h}.pwjson"
  printf '%s\n' 'PGPASSWORD=Pw3xampleOnly' >"${h}.pwenv"
  printf '%s\n' "password='Pw3xampleOnly'" >"${h}.pwq"
  t "secret_scan: a JSON password field" pass test -n "$(secret_scan "${h}.pwjson")"
  t "secret_scan: a PGPASSWORD assignment" pass test -n "$(secret_scan "${h}.pwenv")"
  t "secret_scan: a quoted password assignment" pass test -n "$(secret_scan "${h}.pwq")"

  # traffic 46, observability 52: the answer each routed case must get, and who wrote an answer (the X-Nexus-Service header).
  t "route_want: a JWT-protected path wants 401 from its service" pass test "$(route_want GET /channels workspace)" == 401/workspace
  t "route_want: the search path wants 401 from search" pass test "$(route_want GET '/search?q=hello' search)" == 401/search
  t "route_want: video's /rooms wants 401 from video-calls" pass test "$(route_want POST /rooms video-calls)" == 401/video-calls
  t "route_want: POST /login wants auth's 400" pass test "$(route_want POST /login auth)" == 400/auth
  t "route_want: POST /setup wants auth's 400" pass test "$(route_want POST /setup auth)" == 400/auth
  t "route_want: GET /setup is not POST /setup" pass test "$(route_want GET /setup auth)" == 401/auth
  t "route_want: no case wants 501 any more" fail grep -q 501 <<<"$(for c in "${ROUTE_CASES[@]}" "${VIDEO_CASES[@]}"; do read -r m p s <<<"${c}"; route_want "${m}" "${p}" "${s}"; done)"
  t "route_code: the code alone" pass test "$(route_code POST /login auth)/$(route_code GET /ws realtime-gateway)" == 400/401
  printf 'HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer\r\nX-Nexus-Service: workspace\r\n\r\n' >"${h}.ws"
  printf 'HTTP/1.1 100 Continue\r\nx-nexus-service: wrong\r\n\r\nHTTP/1.1 400 Bad Request\r\nx-nexus-service:   auth  \r\n\r\n' >"${h}.two"
  printf 'HTTP/2 404\r\ncontent-length: 0\r\n\r\n' >"${h}.envoy"
  printf 'HTTP/2 401\r\nx-nexus-service-version: 1\r\nx-not-nexus-service: workspace\r\n\r\n' >"${h}.near"
  printf '%s' '{"error":"not implemented","service":"workspace"}' >"${h}.stubbody"
  t "answer_src: the X-Nexus-Service header, any case" pass test "$(answer_src "${h}.ws")" == workspace
  t "answer_src: the last response's header, trimmed" pass test "$(answer_src "${h}.two")" == auth
  t "answer_src: Envoy's 404 has no service" pass test -z "$(answer_src "${h}.envoy")"
  t "answer_src: headers that only contain the name do not count" pass test -z "$(answer_src "${h}.near")"
  t "answer_src: a stub's JSON body is not a header" pass test -z "$(answer_src "${h}.stubbody")"
  t "answer_src: an empty file gives nothing" pass test -z "$(answer_src "${h}.empty")"
  t "answer_src: a missing file gives nothing" pass test -z "$(answer_src "${h}.missing")"

  # scraped_after: the Ready pods it waits for (not Terminating, not Pending, not unready).
  local pj='{"items":[{"metadata":{"name":"a"},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
    {"metadata":{"name":"b","deletionTimestamp":"x"},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
    {"metadata":{"name":"c"},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"False"}]}},
    {"metadata":{"name":"d"},"status":{"phase":"Pending"}}]}'
  t "JQ_READY_PODS: only the Ready, Running, not deleted pod" pass test "$(jq -r "${JQ_READY_PODS}" <<<"${pj}" | tr '\n' ' ')" == "a "

  # The state group's jq rules (state 6, 12, 13, 35, 36, 38) on inline fixtures, each in both directions.
  local fx="${ROOT}/hack/e2e/selftest" want tenant ens
  want="$(printf '%s\n' "${FREE_SERVICES[@]}" | jq -R . | jq -sc .)"
  t "state 6: one Apply manager (plus Helm and status Updates)" pass jq -e --arg n auth "${JQ_SINGLE_APPLY}" "${fx}/managed-fields-good.json"
  t "state 6: a second Apply manager" fail jq -e --arg n auth "${JQ_SINGLE_APPLY}" "${fx}/managed-fields-two-apply.json"
  t "state 6: the only Apply is another manager" fail jq -e --arg n auth "${JQ_SINGLE_APPLY}" "${fx}/managed-fields-foreign.json"
  ens="${fx}/extendednamespace.json"
  t "state 12: free spec with exactly the default services" pass jq -e --arg t acme --arg want "${want}" "${JQ_ENS_SPEC}" "${ens}"
  t "state 12: video-calls in the services" fail jq -e --arg t acme --arg want "${want}" "${JQ_ENS_SPEC}" <(jq '.spec.services+=["video-calls"]' "${ens}")
  t "state 12: plan subscription" fail jq -e --arg t acme --arg want "${want}" "${JQ_ENS_SPEC}" <(jq '.spec.plan="subscription"' "${ens}")
  t "state 12: another tenantName" fail jq -e --arg t bravo --arg want "${want}" "${JQ_ENS_SPEC}" "${ens}"
  t "state 13: controller owner reference to the Tenant" pass jq -e --arg t acme --arg uid U1 "${JQ_ENS_OWNER}" "${ens}"
  t "state 13: owner uid of another Tenant" fail jq -e --arg t acme --arg uid U2 "${JQ_ENS_OWNER}" "${ens}"
  t "state 13: owner reference without controller" fail jq -e --arg t acme --arg uid U1 "${JQ_ENS_OWNER}" <(jq '.metadata.ownerReferences[0].controller=false' "${ens}")
  t "state 35: Deployment auth gives its kind, ready and replicas" pass test "$(jq -r --arg b auth "${JQ_WORKLOAD}" "${fx}/workloads.json")" == "Deployment 2 2"
  t "state 35: StatefulSet redis without readyReplicas reads 0" pass test "$(jq -r --arg b redis "${JQ_WORKLOAD}" "${fx}/workloads.json")" == "StatefulSet 0 3"
  t "state 35: postgres has no workload (0/0)" pass test "$(jq -r --arg b postgres "${JQ_WORKLOAD}" "${fx}/workloads.json")" == "none 0 0"
  t "state 35: a 1/2 workload does not read as 2/2" fail test "$(jq -r --arg b messaging "${JQ_WORKLOAD}" "${fx}/workloads.json")" == "Deployment 2 2"
  tenant="${fx}/tenant-status.json"
  t "state 36: conditions current, with reasons and messages" pass jq -e "${JQ_CONDITIONS}" "${tenant}"
  t "state 36: a stale condition observedGeneration" fail jq -e "${JQ_CONDITIONS}" <(jq '.status.conditions[1].observedGeneration=2' "${tenant}")
  t "state 36: a stale status.observedGeneration" fail jq -e "${JQ_CONDITIONS}" <(jq '.status.observedGeneration=2' "${tenant}")
  t "state 36: an empty message" fail jq -e "${JQ_CONDITIONS}" <(jq '.status.conditions[0].message=""' "${tenant}")
  t "state 36: a missing reason" fail jq -e "${JQ_CONDITIONS}" <(jq 'del(.status.conditions[0].reason)' "${tenant}")
  local ap='.status.conditions+=[{"type":"AdminProvisioned","status":"True","reason":"AdminActivated","message":"m"}]'
  t "state 38: AdminProvisioned owned by onboarding" pass jq -e "${JQ_ADMIN_ONBOARDED}" <(jq "${ap}|.status.adminProvisioned=true" "${tenant}")
  t "state 38: WaitingForTenantReady, no flags yet" pass jq -e "${JQ_ADMIN_ONBOARDED}" <(jq '.status.conditions+=[{"type":"AdminProvisioned","status":"False","reason":"WaitingForTenantReady","message":"m"}]' "${tenant}")
  t "state 38: no AdminProvisioned condition" fail jq -e "${JQ_ADMIN_ONBOARDED}" "${tenant}"
  t "state 38: a reason the onboarding controller never sets" fail jq -e "${JQ_ADMIN_ONBOARDED}" <(jq "${ap}|.status.conditions[-1].reason=\"Ready\"" "${tenant}")
  t "state 38: two AdminProvisioned conditions" fail jq -e "${JQ_ADMIN_ONBOARDED}" <(jq "${ap}|${ap}" "${tenant}")
  t "state 38: an empty message" fail jq -e "${JQ_ADMIN_ONBOARDED}" <(jq "${ap}|.status.conditions[-1].message=\"\"" "${tenant}")
  t "state 38: a flag set to false" fail jq -e "${JQ_ADMIN_ONBOARDED}" <(jq "${ap}|.status.invitationSent=false" "${tenant}")
  local rj='{"items":[{"spec":{"rules":[{"matches":[{"path":{"type":"Exact","value":"/login"}}]},{"matches":[{"path":{"type":"Exact","value":"/setup"}}]},
    {"matches":[{"path":{"type":"RegularExpression","value":"/channels/[^/]+/members"}}]},{"matches":[{"path":{"type":"PathPrefix","value":"/rooms"}}]}]}}]}'
  t "observability 52: the default catalog routes match neither /users path" pass jq -e "${JQ_ROUTES_NO_USERS}" <<<"${rj}"
  t "observability 52: no HTTPRoutes at all" pass jq -e "${JQ_ROUTES_NO_USERS}" <<<'{"items":[]}'
  t "observability 52: PathPrefix /user-guide is not /users" pass jq -e "${JQ_ROUTES_NO_USERS}" <<<"$(jq '.items[0].spec.rules[3].matches[0].path.value="/user-guide"' <<<"${rj}")"
  t "observability 52: an Exact /users rule" fail jq -e "${JQ_ROUTES_NO_USERS}" <<<"$(jq '.items[0].spec.rules[0].matches[0].path.value="/users"' <<<"${rj}")"
  t "observability 52: PathPrefix /users catches /users/status" fail jq -e "${JQ_ROUTES_NO_USERS}" <<<"$(jq '.items[0].spec.rules[3].matches[0].path.value="/users"' <<<"${rj}")"
  t "observability 52: PathPrefix / catches both" fail jq -e "${JQ_ROUTES_NO_USERS}" <<<"$(jq '.items[0].spec.rules[3].matches[0].path.value="/"' <<<"${rj}")"
  t "observability 52: a regex matching /users/status" fail jq -e "${JQ_ROUTES_NO_USERS}" <<<"$(jq '.items[0].spec.rules[2].matches[0].path.value="/users/[^/]+"' <<<"${rj}")"

  local ty
  ty="$(printf '%s\n' 'spec:' '  admin:' '    email: admin@acme.example.com' '    firstName: Ada' '    lastName: Lovelace' '  displayName: Acme' '  subdomain: acme' |
    redact_admin_yaml)"
  t "redact_admin_yaml hides the admin email and names" fail grep -qE 'example|Ada|Lovelace' <<<"${ty}"
  t "redact_admin_yaml keeps the rest of the spec" pass grep -qx '  subdomain: acme' <<<"${ty}"
  t "redact_admin_yaml keeps the keys" pass test "$(grep -c '<redacted>' <<<"${ty}")" -eq 3

  wh_self_test
  bs_self_test
  hd_self_test
  fin_self_test
  fo_self_test
  sr_self_test

  echo "self-test: ${n} tests, ${fails} failed"
  [[ "${fails}" -eq 0 ]]
}

main() {
  if [[ "${1:-}" == --self-test ]]; then self_test; exit; fi
  local groups=() g
  for g in "$@"; do
    if [[ "${g}" == bootstrap:* ]]; then   # bootstrap:<step,...>: only those bootstrap steps (bs_select_steps)
      bs_select_steps "${g#bootstrap:}" || exit 2
      g=bootstrap
    elif [[ "${g}" == hardening:* ]]; then   # hardening:<step,...>: only those of h1 h2 h3 (hd_select_steps)
      hd_select_steps "${g#hardening:}" || exit 2
      g=hardening
    elif [[ "${g}" == finalizer:* ]]; then   # finalizer:<step,...>: only those of f1 to f6 (fin_select_steps)
      fin_select_steps "${g#finalizer:}" || exit 2
      g=finalizer
    elif [[ "${g}" == search:* ]]; then   # search:<step,...>: only those of s1 to s6 (sr_select_steps)
      sr_select_steps "${g#search:}" || exit 2
      g=search
    fi
    [[ " ${ALL_GROUPS[*]} " == *" ${g} "* ]] || { echo "unknown group ${g}; groups: ${ALL_GROUPS[*]}, or bootstrap:<step,...>, hardening:<step,...>, finalizer:<step,...>, search:<step,...>" >&2; exit 2; }
    groups+=("${g}")
  done
  [[ ${#groups[@]} -gt 0 ]] || groups=("${ALL_GROUPS[@]}")
  for tool in kubectl jq curl python3 sha256sum base64; do
    command -v "${tool}" >/dev/null || { echo "missing tool: ${tool}" >&2; exit 2; }
  done
  python3 -I -c 'import yaml' 2>/dev/null || { echo "python3 needs PyYAML (for the golden comparison)" >&2; exit 2; }
  if [[ " ${groups[*]} " == *" bootstrap "* || " ${groups[*]} " == *" hardening "* || " ${groups[*]} " == *" finalizer "* || " ${groups[*]} " == *" failover "* || " ${groups[*]} " == *" search "* ]]; then
    for tool in helm od; do command -v "${tool}" >/dev/null || { echo "missing tool: ${tool} (bootstrap, hardening, finalizer, failover and search groups)" >&2; exit 2; }; done
  fi
  if [[ " ${groups[*]} " == *" webhooks "* ]]; then
    command -v openssl >/dev/null || { echo "missing tool: openssl (webhooks group, certificate serials)" >&2; exit 2; }
  fi
  k get --raw /readyz >/dev/null || { echo "cluster ${CONTEXT} is not reachable" >&2; exit 2; }
  operator_available || { echo "deploy/${OP_DEPLOY} in ${OP_NS} is not Available" >&2; exit 2; }
  mkdir -p "${EVIDENCE_DIR}"
  cd "${ROOT}" || exit 2
  RUN_START_TS="$(date -u +%FT%TZ)"
  load_blueprints
  for g in "${groups[@]}"; do
    echo "==> group ${g}" >&2
    if ! "group_${g}"; then
      note "STOP: group ${g} could not set up its preconditions; later groups depend on them"
      break
    fi
  done
  operator_log_report
  [[ "${WEBHOOK_GROUPS_RAN}" -eq 1 ]] && webhook_log_report
  [[ "${BOOTSTRAP_RAN}" -eq 1 ]] && bootstrap_log_report
  summary
}

# The webhooks and conflict groups, helpers and self-tests. They use the helpers above.
# shellcheck source=hack/e2e/webhooks.sh
source "${E2E}/webhooks.sh"
# The bootstrap group, helpers and self-tests. They use the helpers of both files above.
# shellcheck source=hack/e2e/bootstrap.sh
source "${E2E}/bootstrap.sh"
# The hardening group (h0 to h9) and its self-tests. It uses the helpers of the three files above.
# shellcheck source=hack/e2e/hardening.sh
source "${E2E}/hardening.sh"
# The finalizer group (f0 to f9) and its self-tests. It uses the helpers of the four files above.
# shellcheck source=hack/e2e/finalizer.sh
source "${E2E}/finalizer.sh"
# The failover group and its self-tests. It uses the helpers of the files above.
# shellcheck source=hack/e2e/failover.sh
source "${E2E}/failover.sh"
# The search group (s0 to s9) and its self-tests. It uses the helpers of the six files above.
# shellcheck source=hack/e2e/search.sh
source "${E2E}/search.sh"

# Sourcing the file (for a dry run of its helpers) defines the functions without running anything.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
