#!/usr/bin/env bash
# Copyright 2026 The TLM Authors
# SPDX-License-Identifier: Apache-2.0
#
# The TLM walkthrough: two tenants on two plans from one YAML, the premium tenant's admin signed in and using the
# app, tenant isolation, then a new app service onboarded with no TLM change.
#
#   1. the catalog: the eight ServiceBlueprints Nexus registers
#   2. two Tenants, nexus-free (plan free) and nexus-premium (plan subscription), as one YAML, applied
#   3. both followed to Ready in parallel; kubectl get tenants shows PLAN and URL; the workspace Deployment runs
#      1/1 replicas on free and 2/2 on subscription
#   4. their routes: GET /channels gets 401 from workspace on both hosts, which names itself in X-Nexus-Service;
#      GET /search has no route yet (Envoy's 404, no header)
#   5. the premium admin signs in: the setup link from the welcome email (Mailpit), a generated secret, POST /setup
#      and POST /login; the JWT stays in a private file and is shown only as $JWT
#   6. the app: a channel, a websocket client, a message, the channel's history and the frame the socket received
#   7. tracing: the message's trace, read from Tempo through the API server and drawn as a span tree, from the
#      gateway through messaging to workspace and realtime-gateway
#   8. isolation: the premium JWT gets 401 on the free tenant's host
#   9. the search blueprint registered: the premium Tenant gets search, and GET /search?q=hello finds the message
#  10. both Tenants deleted and followed until they are gone
#  11. the search blueprint removed again
#
# Usage: hack/walkthrough.sh (or make walkthrough). It needs a running platform with Nexus installed (README
# quickstart), Mailpit and the search operator, and it leaves the cluster as it found it: neither Tenant, no search
# blueprint.
#
# Environment:
#   KUBE_CONTEXT (kind-tlm), NEXUS_DIR (../nexus), TLM_ROOT_DOMAIN (127.0.0.1.nip.io)
#   WALKTHROUGH_PAUSE (1)   seconds to pause after each step, so a recording can be read; 0 for none
#
# Trust: we read the issuer of the gateway's wildcard Certificate from the cluster. With a public ACME issuer
# (Let's Encrypt production) the certificate is publicly trusted, so we run and print curl with no --cacert. With the
# platform CA we run and print --cacert "$CA". With an ACME staging issuer nobody trusts the chain, so we use
# --insecure. Every real call keeps --resolve to 127.0.0.1, so the walkthrough needs no public DNS record.
#
# We print every command we run as "$ ..." (kubectl stands for kubectl --context $KUBE_CONTEXT). We print only
# what we wrote ourselves or what carries no personal data: no Secret, event, log or admin value from the cluster.
# The setup link, the admin's generated secret and the JWT never reach the terminal: they live in a private temp
# directory (mode 0700, files 0600) that we delete on exit, and the commands we print name them as @setup.json,
# @login.json and $JWT. The platform CA goes to the same directory.
#
# The run should take at most TARGET seconds and fails above LIMIT (walkthrough_timing_verdict).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTEXT="${KUBE_CONTEXT:-kind-tlm}"
NEXUS_DIR="${NEXUS_DIR:-${ROOT}/../nexus}"
ROOT_DOMAIN="${TLM_ROOT_DOMAIN:-127.0.0.1.nip.io}"
PAUSE="${WALKTHROUGH_PAUSE:-1}"

FREE=nexus-free
PREMIUM=nexus-premium
FREE_ADMIN_EMAIL=admin@nexus-free.example.com
PREMIUM_ADMIN_EMAIL=admin@nexus-premium.example.com
ADMIN_EMAIL="${PREMIUM_ADMIN_EMAIL}"      # the admin who signs in
MESSAGE="hello from nexus-premium"
SEARCH_FILE="${NEXUS_DIR}/blueprints/extra/search.yaml"
SEARCH_FILE_SHOWN="nexus/blueprints/extra/search.yaml"
SEARCH_RESOURCE=searchservices.nexus.quantaspace.com
SEARCH_OPERATOR=nexus-search-operator
NEXUS_NS=nexus-system
OP_NS=tlm-system
MAIL_NS=platform-mail
MAIL_SVC=mailpit
MAIL_UI_PORT=8025
GATEWAY_NS=envoy-gateway-system
TEMPO_API=/api/v1/namespaces/platform-observability/services/tempo:3200/proxy/api   # Tempo's HTTP API, proxied
TRACE_SERVICES=4  # tlm-gateway, messaging, workspace and realtime-gateway: the trace is whole
WILDCARD_CERT=tlm-gateway-wildcard
SETUP_PATH=/setup
WAIT=300          # the longest we wait for any one step
TARGET=210        # the run should take at most this
LIMIT=270         # and fails above this
HOST=""           # the host the next call goes to; at_tenant sets it

PRIV="" CA="" BODY="" HEADERS="" AUTH="" START=0 DONE=0 WS_PID="" PF_PID="" MP_PORT=""
GET_CODE="" GET_WHO="" TLS_MODE="" TLS_SHOWN=""
TLS_ARGS=()

if [[ -t 1 ]]; then B=$'\e[1m' D=$'\e[2m' G=$'\e[32m' C=$'\e[36m' R=$'\e[31m' N=$'\e[0m'; else B="" D="" G="" C="" R="" N=""; fi

k() { kubectl --context "${CONTEXT}" --request-timeout=30s "$@"; }
step() { printf '\n%s## %s%s\n' "${B}" "$1" "${N}"; }
show() { printf '%s$ %s%s\n' "${C}" "$1" "${N}"; }          # a command, as we want the viewer to read it
run() { show "$*"; k "${@:2}"; }                             # run "kubectl <args>": prints and runs it
say() { printf '%s%s%s\n' "${D}" "$1" "${N}"; }
ok() { printf '%s%s%s\n' "${G}" "$1" "${N}"; }
die() { printf '%swalkthrough: %s%s\n' "${R}" "$1" "${N}" >&2; exit 1; }
pause() { [[ "${PAUSE}" == 0 ]] || sleep "${PAUSE}"; }
elapsed() { printf '%3ds' $((SECONDS - $1)); }
private() { : >"$1" && chmod 600 "$1"; }                     # <file>: empty, and only we can read it
at_tenant() { HOST="$1.${ROOT_DOMAIN}"; }

# walkthrough_timing_verdict <seconds>: 0 within LIMIT (with a note on stderr past TARGET), 1 above LIMIT.
walkthrough_timing_verdict() {
  if (($1 > LIMIT)); then echo "walkthrough: took $1s, over the ${LIMIT}s limit" >&2; return 1; fi
  (($1 <= TARGET)) || echo "walkthrough: took $1s, over the ${TARGET}s target" >&2
  return 0
}

stop_pid() { [[ -n "$1" ]] && { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; }; return 0; }

# On any exit: the background clients and the private directory go; after a failure or an interrupt, both
# Tenants and the blueprint go too.
cleanup() {
  stop_pid "${WS_PID}"
  stop_pid "${PF_PID}"
  [[ -n "${PRIV}" ]] && rm -rf "${PRIV}"
  [[ "${DONE}" -eq 1 ]] && return
  echo "walkthrough: stopped early; removing Tenants ${FREE} and ${PREMIUM} and the search blueprint" >&2
  k delete tenant "${FREE}" "${PREMIUM}" --ignore-not-found --wait=false >/dev/null 2>&1
  k delete serviceblueprint search --ignore-not-found --wait=false >/dev/null 2>&1
}

# until_ok <seconds> <cmd...>: polls every second until the command succeeds.
until_ok() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    ((SECONDS < end)) || return 1
    sleep 1
  done
}

tenant_gone() { ! k get tenant "$1" >/dev/null 2>&1; }
namespace_gone() { ! k get namespace "tenant-$1" >/dev/null 2>&1; }
tenants_gone() { tenant_gone "${FREE}" && tenant_gone "${PREMIUM}"; }
no_search_anywhere() { local o; o="$(k get "${SEARCH_RESOURCE}" -A -o name 2>/dev/null)" && [[ -z "${o}" ]]; }
available() { [[ "$(k -n "$1" get deploy "$2" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)" == True ]]; }
phase() { k get tenant "$1" -o jsonpath='{.status.phase}' 2>/dev/null; }
cond() { k get tenant "$1" -o jsonpath="{.status.conditions[?(@.type==\"$2\")].status}" 2>/dev/null; }
tenant_ready() { [[ "$(phase "$1")" == Ready && "$(cond "$1" TenantReady)" == True ]]; }
invitation_sent() { [[ "$(k get tenant "$1" -o jsonpath='{.status.invitationSent}' 2>/dev/null)" == true ]]; }
has_search() {
  [[ "$(k get tenant "$1" -o json 2>/dev/null | jq -r 'any(.status.services[]?; .name == "search")')" == true ]] &&
    [[ "$(cond "$1" SearchServiceReady)" == True ]] && tenant_ready "$1"
}
# workspace_replicas <tenant> <want>: the workspace Deployment has <want> replicas, all ready.
workspace_replicas() {
  [[ "$(k -n "tenant-$1" get deploy workspace -o jsonpath='{.spec.replicas}/{.status.readyReplicas}' 2>/dev/null)" == "$2/$2" ]]
}

# message_trace <since>: the ID of the newest trace of the premium tenant's POST /messages since <since> (epoch
# seconds), once Tempo has spans from all TRACE_SERVICES services. The collector batches spans, so a trace arrives
# in parts.
message_trace() {
  local q id
  q="$(jq -rn --arg t "${PREMIUM}" '"{ resource.tenant = \"\($t)\" && name = \"POST /messages\" }" | @uri')"
  # Tempo's start and end select storage blocks, not traces, so older traces can come back: keep the newest one
  # that started at or after <since>.
  id="$(k get --raw "${TEMPO_API}/search?q=${q}&start=$1&end=$(($(date +%s) + 60))&limit=50" 2>/dev/null |
    jq -r --argjson since "$1" '[.traces[]? | select((.startTimeUnixNano | tonumber) >= $since * 1e9)]
      | sort_by(.startTimeUnixNano | tonumber) | last | .traceID // empty')" && [[ -n "${id}" ]] || return 1
  k get --raw "${TEMPO_API}/traces/${id}" >"${PRIV}/trace.json" 2>/dev/null || return 1
  [[ "$(jq '[.batches[].resource.attributes[] | select(.key == "service.name") | .value.stringValue] | unique | length' \
    "${PRIV}/trace.json")" -ge "${TRACE_SERVICES}" ]] || return 1
  printf '%s' "${id}" >"${PRIV}/trace.id"
}

# span_tree <trace.json>: one line per span, as a tree in start order: service, span name, duration in ms.
span_tree() {
  jq -r '
    [.batches[] | (.resource.attributes[] | select(.key == "service.name") | .value.stringValue) as $svc
      | .scopeSpans[].spans[]
      | {id: .spanId, p: (.parentSpanId // ""), svc: $svc, name: .name, t: (.startTimeUnixNano | tonumber),
         ms: ((((.endTimeUnixNano | tonumber) - (.startTimeUnixNano | tonumber)) / 1e5 | round) / 10)}] as $all
    | ($all | map(.id)) as $ids
    | def line($s): "\($s.svc): \($s.name)  \($s.ms) ms";
      def tree($id; $pre):
        ([$all[] | select(.p == $id)] | sort_by(.t)) as $k
        | range(0; $k | length) as $i | ($i == ($k | length) - 1) as $last
        | "\($pre)\(if $last then "└─ " else "├─ " end)\(line($k[$i]))",
          tree($k[$i].id; $pre + (if $last then "   " else "│  " end));
      ($all | map(select(.p as $p | $ids | index($p) | not)) | sort_by(.t))[]
      | "  \(line(.))", tree(.id; "  ")' "$1"
}

# follow <seconds> <since> <check> <tenant...>: one line per phase change of each Tenant, with the time since
# <since>, until check <tenant> passes for all of them.
follow() {
  local -A last=()
  local secs="$1" since="$2" check="$3" t p pending end
  shift 3
  end=$((SECONDS + secs))
  while :; do
    pending=0
    for t in "$@"; do
      p="$(phase "${t}")"
      if tenant_gone "${t}"; then p="(gone)"; fi
      if [[ "${p}" != "${last[${t}]-@}" ]]; then
        printf '  [%s] %s: %s\n' "$(elapsed "${since}")" "${t}" "${p:-(none yet)}"
        last[${t}]="${p}"
      fi
      "${check}" "${t}" || pending=1
    done
    ((pending == 0)) && return 0
    ((SECONDS < end)) || return 1
    sleep 1
  done
}

# service_of <headers file>: the X-Nexus-Service of the last response in a curl -D file; empty for Envoy's own.
service_of() {
  tr -d '\r' <"$1" 2>/dev/null | awk 'toupper($0) ~ /^HTTP\// { s = "" }
    { i = index($0, ":"); if (i > 1 && tolower(substr($0, 1, i - 1)) == "x-nexus-service") { v = substr($0, i + 1); gsub(/^[ \t]+|[ \t]+$/, "", v); s = v } }
    END { if (s != "") print s }'
}

# tls_mode: platform (the platform CA signs the gateway certificate), public (a production ACME issuer, trusted by
# the system store) or staging (an ACME staging issuer, trusted by nobody). We read it from the wildcard
# Certificate's issuer on the cluster, so the viewer never sees a switch.
tls_mode() {
  local issuer server
  issuer="$(k -n "${GATEWAY_NS}" get certificate "${WILDCARD_CERT}" -o jsonpath='{.spec.issuerRef.name}' 2>/dev/null)"
  [[ -n "${issuer}" ]] || return 1
  server="$(k get clusterissuer "${issuer}" -o jsonpath='{.spec.acme.server}' 2>/dev/null)"
  if [[ -z "${server}" ]]; then echo platform; elif [[ "${server}" == *staging* ]]; then echo staging; else echo public; fi
}

# call <method> <path> [JSON body file] [auth]: one request through the Gateway to ${HOST}; with auth, the bearer
# header comes from the private file (curl -H @file). Sets GET_CODE and GET_WHO (the X-Nexus-Service, or envoy).
call() {
  local args=(-X "$1")
  [[ -n "${3:-}" ]] && args+=(--json "@$3")
  [[ -n "${4:-}" ]] && args+=(-H "@${AUTH}")
  GET_CODE="$(curl -s --max-time 15 "${args[@]}" "${TLS_ARGS[@]}" --resolve "${HOST}:443:127.0.0.1" -D "${HEADERS}" -o "${BODY}" \
    -w '%{http_code}' "https://${HOST}$2")"
  GET_WHO="$(service_of "${HEADERS}")"
  GET_WHO="${GET_WHO:-envoy}"
}
# answer: the status code and who answered, as one line.
answer() {
  if [[ "${GET_WHO}" == envoy ]]; then
    printf '  HTTP %s from Envoy (no x-nexus-service header: no route for this path)\n' "${GET_CODE}"
  else
    printf '  HTTP %s\n  x-nexus-service: %s\n' "${GET_CODE}" "${GET_WHO}"
  fi
}
body() { printf '  %s\n' "$(jq -c . "${BODY}" 2>/dev/null | head -c "${1:-160}")"; }   # the answer's JSON, cut short

# get_until <path> <code> <who> [auth]: a new route takes a moment to reach Envoy, so we retry for up to 20s.
get_until() {
  local end=$((SECONDS + 20)) auth="${4:-}"
  if [[ -n "${auth}" ]]; then show "curl -s -i -H \"Authorization: Bearer \$JWT\"${TLS_SHOWN} https://${HOST}$1"; else show "curl -s -i${TLS_SHOWN} https://${HOST}$1"; fi
  while :; do
    call GET "$1" "" "${auth}"
    [[ "${GET_CODE}" == "$2" && "${GET_WHO}" == "$3" ]] && { answer; return 0; }
    ((SECONDS < end)) || { answer; return 1; }
    sleep 1
  done
}

# Mailpit's API through a port-forward on a free local port.
mailpit_start() {
  local i
  "$(type -P kubectl)" --context "${CONTEXT}" -n "${MAIL_NS}" port-forward "svc/${MAIL_SVC}" ":${MAIL_UI_PORT}" >"${PRIV}/pf.out" 2>&1 &
  PF_PID=$!
  for i in $(seq 50); do
    MP_PORT="$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+) -> [0-9]+$/\1/p' "${PRIV}/pf.out" | head -1)"
    [[ -n "${MP_PORT}" ]] && return 0
    kill -0 "${PF_PID}" 2>/dev/null || return 1
    sleep 0.2
  done
  return 1
}
mailpit() { curl -s --max-time 10 "http://127.0.0.1:${MP_PORT}$1"; }

# setup_link_to <file>: the setup link of the newest welcome email to the admin that links to ${HOST}, into a
# private file; nothing is printed.
setup_link_to() {
  local id q re link
  q="$(jq -rn --arg a "${ADMIN_EMAIL}" '"to:\"\($a)\""|@uri')"
  re="https://${HOST//./\\.}${SETUP_PATH}[?#]token=[A-Za-z0-9_%~-]+"
  for id in $(mailpit "/api/v1/search?limit=50&query=${q}" | jq -r '.messages[]?.ID'); do
    link="$(mailpit "/api/v1/message/${id}" | jq -r '.Text // ""' | grep -oE -- "${re}" | head -1)"
    [[ -n "${link}" ]] || continue
    private "$1"
    printf '%s' "${link}" >"$1"
    return 0
  done
  return 1
}

# ws_frame <file> <message id>: the message.created frame for that message, compact, if the socket received it.
ws_frame() { jq -c --arg id "$2" 'select(.type == "message.created" and .message.id == $id)' "$1" 2>/dev/null | head -1; }

# tenant_doc <name> <display name> <plan> <first> <last> <email>: the Tenant as YAML.
tenant_doc() {
  printf 'apiVersion: tlm.quantaspace.com/v1alpha1\nkind: Tenant\nmetadata:\n  name: %s\nspec:\n  displayName: %s\n  subdomain: %s\n  plan: %s\n  admin:\n    firstName: %s\n    lastName: %s\n    email: %s\n' \
    "$1" "$2" "$1" "$3" "$4" "$5" "$6"
}

# ---------------------------------------------------------------------------------------------------

main() {
  set -uo pipefail
  local tool leftover n doc t0 t1 t2 total link tok cid mid frame i t
  PRIV="$(mktemp -d)"
  chmod 700 "${PRIV}"
  CA="${PRIV}/ca.crt" BODY="${PRIV}/body" HEADERS="${PRIV}/headers" AUTH="${PRIV}/auth.h"
  START=${SECONDS}
  trap cleanup EXIT
  trap 'exit 130' INT TERM

  for tool in kubectl jq curl openssl python3; do command -v "${tool}" >/dev/null || die "missing tool: ${tool}"; done
  [[ -f "${SEARCH_FILE}" ]] || die "no ${SEARCH_FILE_SHOWN} (set NEXUS_DIR)"
  k get --raw /readyz >/dev/null 2>&1 || die "cluster ${CONTEXT} is not reachable"
  available "${OP_NS}" tlm-tenant-operator || die "the tenant operator is not Available"
  available "${OP_NS}" tlm-extended-namespace-operator || die "the ExtendedNamespace operator is not Available"
  available "${NEXUS_NS}" "${SEARCH_OPERATOR}" || die "${SEARCH_OPERATOR} is not Available (cd nexus && make install-operators)"
  available "${MAIL_NS}" "${MAIL_SVC}" || die "Mailpit is not Available in ${MAIL_NS} (make platform-up installs it)"
  k get crd "${SEARCH_RESOURCE}" >/dev/null 2>&1 || die "CRD ${SEARCH_RESOURCE} is missing"
  TLS_MODE="$(tls_mode)" || die "could not read the issuer of ${WILDCARD_CERT} in ${GATEWAY_NS}"
  case "${TLS_MODE}" in
    platform)
      private "${CA}"
      k -n platform-pki get secret platform-root-ca -o 'jsonpath={.data.ca\.crt}' | base64 -d >"${CA}" 2>/dev/null
      [[ -s "${CA}" ]] || die "could not read the platform CA certificate"
      TLS_ARGS=(--cacert "${CA}") TLS_SHOWN=' --cacert "$CA"' ;;
    staging) TLS_ARGS=(--insecure) TLS_SHOWN=' --insecure' ;;
    public) TLS_ARGS=() TLS_SHOWN='' ;;
  esac
  private "${BODY}"
  private "${HEADERS}"
  leftover=""
  for t in "${FREE}" "${PREMIUM}"; do
    tenant_gone "${t}" && continue
    leftover+=" a Tenant ${t},"
    k delete tenant "${t}" --wait=false >/dev/null || die "could not delete the leftover Tenant ${t}"
    until_ok "${WAIT}" tenant_gone "${t}" || die "the leftover Tenant ${t} did not go away"
  done
  if k get serviceblueprint search >/dev/null 2>&1; then
    leftover+=" the search blueprint,"
    k delete serviceblueprint search --wait=false >/dev/null || die "could not delete the leftover search blueprint"
  fi
  until_ok "${WAIT}" no_search_anywhere || die "SearchService objects are left from an earlier run"
  printf '%spreflight: cluster %s, both TLM operators Available, Mailpit, the search operator and its CRD present, certificate trust: %s%s%s\n' \
    "${D}" "${CONTEXT}" "${TLS_MODE}" "${leftover:+, removed${leftover%,}}" "${N}"

  step "1. Nexus registers its services with TLM as ServiceBlueprints"
  run kubectl get serviceblueprints
  n="$(k get serviceblueprints --no-headers | wc -l)"
  say "${n} blueprints: TLM deploys each one into every Tenant it applies to"
  pause

  step "2. Two tenants on two plans, one YAML"
  doc="$(tenant_doc "${FREE}" "Nexus Free" free Ada Lovelace "${FREE_ADMIN_EMAIL}")
---
$(tenant_doc "${PREMIUM}" "Nexus Premium" subscription Grace Hopper "${PREMIUM_ADMIN_EMAIL}")"
  show "kubectl apply -f - <<'EOF'"
  printf '%s\nEOF\n' "${doc}"
  k apply -f - <<<"${doc}" || die "kubectl apply failed"
  t0=${SECONDS}
  pause

  step "3. TLM provisions both: namespace, certificates, data stores, every service, routes"
  show "kubectl get tenants -w   # we print each phase change"
  follow "${WAIT}" "${t0}" tenant_ready "${FREE}" "${PREMIUM}" || die "the Tenants were not Ready within ${WAIT}s"
  until_ok 60 workspace_replicas "${FREE}" 1 || die "workspace in ${FREE} did not reach 1/1 replicas"
  until_ok 60 workspace_replicas "${PREMIUM}" 2 || die "workspace in ${PREMIUM} did not reach 2/2 replicas"
  run kubectl get tenants "${FREE}" "${PREMIUM}"
  ok "both Tenants are Ready after $((SECONDS - t0))s"
  say "(the plan sets the replicas: workspace runs 1/1 on free and 2/2 on subscription)"
  run kubectl get deployment workspace -n "tenant-${FREE}"
  run kubectl get deployment workspace -n "tenant-${PREMIUM}"
  pause

  step "4. Each tenant has its own host; each service answers on its own paths; search does not exist yet"
  at_tenant "${FREE}"
  get_until /channels 401 workspace || die "GET /channels did not reach the workspace service on ${HOST}"
  at_tenant "${PREMIUM}"
  get_until /channels 401 workspace || die "GET /channels did not reach the workspace service on ${HOST}"
  say "(every service refuses an anonymous call, and names itself)"
  get_until /search 404 envoy || die "GET /search was routed before search was registered"
  pause

  step "5. The premium admin signs in with the link from the welcome email"
  until_ok 120 invitation_sent "${PREMIUM}" || die "Tenant ${PREMIUM} sent no welcome email within 120s"
  mailpit_start || die "could not port-forward to Mailpit"
  link="${PRIV}/link"
  until_ok 30 setup_link_to "${link}" || die "no welcome email to ${ADMIN_EMAIL} links to https://${HOST}${SETUP_PATH}"
  stop_pid "${PF_PID}"
  PF_PID=""
  say "(the link from the email in Mailpit and a generated secret stay in private files; we show neither)"
  tok="${PRIV}/tok" && private "${tok}"
  python3 -I -c 'import sys, urllib.parse; t = open(sys.argv[1]).read().split("token=", 1)[1].split("&", 1)[0]; sys.stdout.write(urllib.parse.unquote(t))' "${link}" >"${tok}" ||
    die "could not read the setup link"
  private "${PRIV}/secret"
  openssl rand -base64 24 | tr -d '\n' >"${PRIV}/secret"
  private "${PRIV}/setup.json"
  jq -cn --rawfile t "${tok}" --rawfile p "${PRIV}/secret" '{token:$t,password:$p}' >"${PRIV}/setup.json"
  show "curl -s --json @setup.json https://${HOST}${SETUP_PATH}"
  call POST "${SETUP_PATH}" "${PRIV}/setup.json"
  [[ "${GET_CODE}" == 200 ]] || die "POST ${SETUP_PATH} answered ${GET_CODE}"
  body
  private "${PRIV}/login.json"
  jq -cn --arg e "${ADMIN_EMAIL}" --rawfile p "${PRIV}/secret" '{email:$e,password:$p}' >"${PRIV}/login.json"
  show "JWT=\$(curl -s --json @login.json https://${HOST}/login | jq -r .token)"
  call POST /login "${PRIV}/login.json"
  [[ "${GET_CODE}" == 503 ]] && { sleep 2; call POST /login "${PRIV}/login.json"; }   # auth's bcrypt cap: one retry
  [[ "${GET_CODE}" == 200 ]] || die "POST /login answered ${GET_CODE}"
  private "${AUTH}"
  printf 'Authorization: Bearer %s\n' "$(jq -r .token "${BODY}")" >"${AUTH}"
  : >"${BODY}"
  rm -f "${tok}" "${link}" "${PRIV}/secret" "${PRIV}/setup.json" "${PRIV}/login.json"
  printf '  HTTP 200 (the JWT stays in $JWT)\n'
  ok "the admin is signed in"
  pause

  step "6. The admin uses the app: a channel, a live socket, a message"
  private "${PRIV}/channel.json"
  printf '%s' '{"name":"launch"}' >"${PRIV}/channel.json"
  show "curl -s -H \"Authorization: Bearer \$JWT\" --json '{\"name\":\"launch\"}'${TLS_SHOWN} https://${HOST}/channels"
  call POST /channels "${PRIV}/channel.json" auth
  [[ "${GET_CODE}" == 201 ]] || die "POST /channels answered ${GET_CODE}"
  answer
  body 200
  cid="$(jq -r .id "${BODY}")"
  show "curl -sN -H \"Authorization: Bearer \$JWT\"${TLS_SHOWN} wss://${HOST}/ws > ws.out &"
  private "${PRIV}/ws.out"
  curl -sN --http1.1 --max-time 60 -H "@${AUTH}" "${TLS_ARGS[@]}" --resolve "${HOST}:443:127.0.0.1" -D "${PRIV}/ws.h" \
    "wss://${HOST}/ws" >"${PRIV}/ws.out" 2>/dev/null &
  WS_PID=$!
  until_ok 10 grep -sqE '^HTTP/1\.1 101' "${PRIV}/ws.h" || die "the websocket was not upgraded"
  private "${PRIV}/msg.json"
  jq -cn --arg c "${cid}" --arg m "${MESSAGE}" '{channelId:$c,text:$m}' >"${PRIV}/msg.json"
  posted_at=$(date +%s)
  show "curl -s -H \"Authorization: Bearer \$JWT\" --json '{\"channelId\":\"${cid}\",\"text\":\"${MESSAGE}\"}'${TLS_SHOWN} https://${HOST}/messages"
  call POST /messages "${PRIV}/msg.json" auth
  [[ "${GET_CODE}" == 201 ]] || die "POST /messages answered ${GET_CODE}"
  answer
  mid="$(jq -r .id "${BODY}")"
  show "curl -s -H \"Authorization: Bearer \$JWT\"${TLS_SHOWN} https://${HOST}/channels/${cid}/messages"
  call GET "/channels/${cid}/messages" "" auth
  [[ "${GET_CODE}" == 200 ]] || die "GET /channels/${cid}/messages answered ${GET_CODE}"
  answer
  printf '  %s message(s), newest: "%s"\n' "$(jq '.messages|length' "${BODY}")" "$(jq -r '.messages[0].text' "${BODY}")"
  show "cat ws.out   # what the socket received"
  frame=""
  for i in $(seq 50); do frame="$(ws_frame "${PRIV}/ws.out" "${mid}")" && [[ -n "${frame}" ]] && break; sleep 0.1; done
  [[ -n "${frame}" ]] || die "the websocket did not receive the message"
  printf '  %s\n' "$(head -c 200 <<<"${frame}")"
  stop_pid "${WS_PID}"
  WS_PID=""
  ok "the message is stored and was pushed to the open socket"
  pause

  step "7. Every request is traced: the message, from the gateway through three services"
  show "TEMPO=${TEMPO_API}   # Tempo's API, through the API server"
  show "kubectl get --raw \"\$TEMPO/search?q={ resource.tenant = \\\"${PREMIUM}\\\" && name = \\\"POST /messages\\\" }\""
  until_ok 90 message_trace "$((posted_at - 5))" || die "Tempo had no whole trace of POST /messages within 90s"
  trace_id="$(cat "${PRIV}/trace.id")"
  printf '  trace %s\n' "${trace_id}"
  show "kubectl get --raw \"\$TEMPO/traces/${trace_id}\"   # drawn as a span tree"
  span_tree "${PRIV}/trace.json"
  ok "one trace: Envoy, then messaging, which asked workspace about the channel and handed off to realtime-gateway"
  say "(the same trace in Grafana: Explore, data source Tempo, trace ID ${trace_id})"
  pause

  step "8. Tenants are isolated: the premium JWT means nothing on the free tenant"
  at_tenant "${FREE}"
  say "(the same JWT, sent to ${HOST})"
  get_until /channels 401 workspace auth || die "the premium JWT was not refused by ${HOST}"
  at_tenant "${PREMIUM}"
  pause

  step "9. Nexus adds a search service: one new blueprint, no TLM change"
  show "grep -v '^ *#' ${SEARCH_FILE_SHOWN}   # the blueprint, without its comments"
  grep -v '^ *#' "${SEARCH_FILE}"
  show "kubectl apply --server-side -f ${SEARCH_FILE_SHOWN}"
  k apply --server-side -f "${SEARCH_FILE}" || die "kubectl apply failed"
  t1=${SECONDS}
  show "kubectl get tenant ${PREMIUM} -w   # until search is one of its services"
  follow "${WAIT}" "${t1}" has_search "${PREMIUM}" || die "Tenant ${PREMIUM} did not get search within ${WAIT}s"
  ok "Tenant ${PREMIUM} runs search, Ready again after $((SECONDS - t1))s"
  run kubectl get httproutes -n "tenant-${PREMIUM}"
  get_until "/search?q=hello" 200 search auth || die "GET /search?q=hello did not reach the search service"
  body 200
  say "(search reached through the tenant's new route, and it finds the message)"
  pause

  step "10. Deleting the tenants removes everything TLM created for them"
  show "kubectl delete tenants ${FREE} ${PREMIUM} --wait=false"
  k delete tenant "${FREE}" "${PREMIUM}" --wait=false || die "kubectl delete failed"
  t2=${SECONDS}
  show "kubectl get tenants -w   # until both are gone"
  follow "${WAIT}" "${t2}" tenant_gone "${FREE}" "${PREMIUM}" || die "the Tenants were not gone within ${WAIT}s"
  until_ok 60 namespace_gone "${FREE}" || die "namespace tenant-${FREE} was still there 60s after the Tenant went"
  until_ok 60 namespace_gone "${PREMIUM}" || die "namespace tenant-${PREMIUM} was still there 60s after the Tenant went"
  ok "both Tenants and their namespaces are gone after $((SECONDS - t2))s"
  pause

  step "11. Removing the blueprint takes search away again"
  show "kubectl delete -f ${SEARCH_FILE_SHOWN}"
  k delete -f "${SEARCH_FILE}" --wait=false || die "kubectl delete failed"
  until_ok "${WAIT}" no_search_anywhere || die "SearchService objects remain ${WAIT}s after the blueprint went"
  run kubectl get serviceblueprints
  ok "back to $(k get serviceblueprints --no-headers | wc -l) blueprints"

  total=$((SECONDS - START))
  DONE=1
  printf '\n%swalkthrough finished in %ds%s\n' "${B}" "${total}" "${N}"
  walkthrough_timing_verdict "${total}" || exit 1
  exit 0
}

# Sourced (the e2e self-test reads walkthrough_timing_verdict), nothing runs.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
