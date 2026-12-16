#!/usr/bin/env bash
# Copyright 2026 The TLM Authors
# SPDX-License-Identifier: Apache-2.0
#
# The TLM demo: a tenant from one custom resource, its admin signed in and using the app, then a new app service
# onboarded with no TLM change.
#
#   1. the catalog: the eight ServiceBlueprints Nexus registers
#   2. a Tenant, as YAML, applied
#   3. the Tenant followed to Ready
#   4. its routes: GET /channels gets 401 from workspace, which names itself in X-Nexus-Service; GET /search has no
#      route yet (Envoy's 404, no header)
#   5. the admin signs in: the setup link from the welcome email (Mailpit), a generated secret, POST /setup and
#      POST /login; the JWT stays in a private file and is shown only as $JWT
#   6. the app: a channel, a websocket client, a message, the channel's history and the frame the socket received
#   7. the search blueprint registered: the Tenant gets search, and GET /search?q=hello finds the message
#   8. the Tenant deleted and followed until it is gone
#   9. the search blueprint removed again
#
# Usage: hack/demo.sh (or make demo). It needs a running platform with Nexus installed (README quickstart), Mailpit
# and the search operator, and it leaves the cluster as it found it: no demo Tenant, no search blueprint.
#
# Environment:
#   KUBE_CONTEXT (kind-tlm), NEXUS_DIR (../nexus), TLM_ROOT_DOMAIN (127.0.0.1.nip.io)
#   DEMO_TENANT (demo)   the Tenant's name and subdomain
#   DEMO_PAUSE (1)       seconds to pause after each step, so a recording can be read; 0 for none
#
# We print every command we run as "$ ..." (kubectl stands for kubectl --context $KUBE_CONTEXT). We print only
# what we wrote ourselves or what carries no personal data: no Secret, event, log or admin value from the cluster.
# The setup link, the admin's generated secret and the JWT never reach the terminal: they live in a private temp
# directory (mode 0700, files 0600) that we delete on exit, and the commands we print name them as @setup.json,
# @login.json and $JWT. The platform CA goes to the same directory.
#
# The run should take at most TARGET seconds and fails above LIMIT (demo_timing_verdict).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTEXT="${KUBE_CONTEXT:-kind-tlm}"
NEXUS_DIR="${NEXUS_DIR:-${ROOT}/../nexus}"
ROOT_DOMAIN="${TLM_ROOT_DOMAIN:-127.0.0.1.nip.io}"
TENANT="${DEMO_TENANT:-demo}"
PAUSE="${DEMO_PAUSE:-1}"

SEARCH_FILE="${NEXUS_DIR}/blueprints/extra/search.yaml"
SEARCH_FILE_SHOWN="nexus/blueprints/extra/search.yaml"
SEARCH_RESOURCE=searchservices.nexus.quantaspace.com
SEARCH_OPERATOR=nexus-search-operator
NEXUS_NS=nexus-system
OP_NS=tlm-system
MAIL_NS=platform-mail
MAIL_SVC=mailpit
MAIL_UI_PORT=8025
ADMIN_EMAIL=admin@example.com
SETUP_PATH=/setup
WAIT=300          # the longest we wait for any one step
TARGET=210        # the run should take at most this
LIMIT=270         # and fails above this
HOST="${TENANT}.${ROOT_DOMAIN}"

PRIV="" CA="" BODY="" HEADERS="" AUTH="" START=0 DONE=0 WS_PID="" PF_PID="" MP_PORT=""
GET_CODE="" GET_WHO=""

if [[ -t 1 ]]; then B=$'\e[1m' D=$'\e[2m' G=$'\e[32m' C=$'\e[36m' R=$'\e[31m' N=$'\e[0m'; else B="" D="" G="" C="" R="" N=""; fi

k() { kubectl --context "${CONTEXT}" --request-timeout=30s "$@"; }
step() { printf '\n%s## %s%s\n' "${B}" "$1" "${N}"; }
show() { printf '%s$ %s%s\n' "${C}" "$1" "${N}"; }          # a command, as we want the viewer to read it
run() { show "$*"; k "${@:2}"; }                             # run "kubectl <args>": prints and runs it
say() { printf '%s%s%s\n' "${D}" "$1" "${N}"; }
ok() { printf '%s%s%s\n' "${G}" "$1" "${N}"; }
die() { printf '%sdemo: %s%s\n' "${R}" "$1" "${N}" >&2; exit 1; }
pause() { [[ "${PAUSE}" == 0 ]] || sleep "${PAUSE}"; }
elapsed() { printf '%3ds' $((SECONDS - $1)); }
private() { : >"$1" && chmod 600 "$1"; }                     # <file>: empty, and only we can read it

# demo_timing_verdict <seconds>: 0 within LIMIT (with a note on stderr past TARGET), 1 above LIMIT.
demo_timing_verdict() {
  if (($1 > LIMIT)); then echo "demo: took $1s, over the ${LIMIT}s limit" >&2; return 1; fi
  (($1 <= TARGET)) || echo "demo: took $1s, over the ${TARGET}s target" >&2
  return 0
}

stop_pid() { [[ -n "$1" ]] && { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; }; return 0; }

# On any exit: the background clients and the private directory go; after a failure or an interrupt, the demo
# Tenant and the blueprint go too.
cleanup() {
  stop_pid "${WS_PID}"
  stop_pid "${PF_PID}"
  [[ -n "${PRIV}" ]] && rm -rf "${PRIV}"
  [[ "${DONE}" -eq 1 ]] && return
  echo "demo: stopped early; removing Tenant ${TENANT} and the search blueprint" >&2
  k delete tenant "${TENANT}" --ignore-not-found --wait=false >/dev/null 2>&1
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

tenant_gone() { ! k get tenant "${TENANT}" >/dev/null 2>&1; }
namespace_gone() { ! k get namespace "tenant-${TENANT}" >/dev/null 2>&1; }
no_search_anywhere() { local o; o="$(k get "${SEARCH_RESOURCE}" -A -o name 2>/dev/null)" && [[ -z "${o}" ]]; }
available() { [[ "$(k -n "$1" get deploy "$2" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)" == True ]]; }
phase() { k get tenant "${TENANT}" -o jsonpath='{.status.phase}' 2>/dev/null; }
cond() { k get tenant "${TENANT}" -o jsonpath="{.status.conditions[?(@.type==\"$1\")].status}" 2>/dev/null; }
tenant_ready() { [[ "$(phase)" == Ready && "$(cond TenantReady)" == True ]]; }
invitation_sent() { [[ "$(k get tenant "${TENANT}" -o jsonpath='{.status.invitationSent}' 2>/dev/null)" == true ]]; }
has_search() {
  [[ "$(k get tenant "${TENANT}" -o json 2>/dev/null | jq -r 'any(.status.services[]?; .name == "search")')" == true ]] &&
    [[ "$(cond SearchServiceReady)" == True ]] && tenant_ready
}

# follow <seconds> <done-check> <since>: one line per phase change of the Tenant, with the time since <since>,
# until the check passes.
follow() {
  local check="$2" since="$3" last="" p end=$((SECONDS + $1))
  while :; do
    p="$(phase)"
    if tenant_gone; then p="(gone)"; fi
    if [[ "${p}" != "${last}" ]]; then
      printf '  [%s] phase: %s\n' "$(elapsed "${since}")" "${p:-(none yet)}"
      last="${p}"
    fi
    "${check}" && return 0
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

# call <method> <path> [JSON body file] [auth]: one request through the Gateway; with auth, the bearer header
# comes from the private file (curl -H @file). Sets GET_CODE and GET_WHO (the X-Nexus-Service, or envoy).
call() {
  local args=(-X "$1")
  [[ -n "${3:-}" ]] && args+=(--json "@$3")
  [[ -n "${4:-}" ]] && args+=(-H "@${AUTH}")
  GET_CODE="$(curl -s --max-time 15 "${args[@]}" --cacert "${CA}" --resolve "${HOST}:443:127.0.0.1" -D "${HEADERS}" -o "${BODY}" \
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
  if [[ -n "${auth}" ]]; then show "curl -s -i -H \"Authorization: Bearer \$JWT\" --cacert \"\$CA\" https://${HOST}$1"; else show "curl -s -i --cacert \"\$CA\" https://${HOST}$1"; fi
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

# setup_link_to <file>: the setup link of the newest welcome email to the admin that links to this Tenant's host,
# into a private file; nothing is printed.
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

# ---------------------------------------------------------------------------------------------------

main() {
  set -uo pipefail
  local tool leftover n doc t0 t1 t2 total link tok cid mid frame i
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
  private "${CA}"
  k -n platform-pki get secret platform-root-ca -o 'jsonpath={.data.ca\.crt}' | base64 -d >"${CA}" 2>/dev/null
  [[ -s "${CA}" ]] || die "could not read the platform CA certificate"
  private "${BODY}"
  private "${HEADERS}"
  leftover=""
  if ! tenant_gone; then
    leftover+=" a Tenant ${TENANT},"
    k delete tenant "${TENANT}" --wait=false >/dev/null || die "could not delete the leftover Tenant ${TENANT}"
    until_ok "${WAIT}" tenant_gone || die "the leftover Tenant ${TENANT} did not go away"
  fi
  if k get serviceblueprint search >/dev/null 2>&1; then
    leftover+=" the search blueprint,"
    k delete serviceblueprint search --wait=false >/dev/null || die "could not delete the leftover search blueprint"
  fi
  until_ok "${WAIT}" no_search_anywhere || die "SearchService objects are left from an earlier run"
  printf '%spreflight: cluster %s, both TLM operators Available, Mailpit, the search operator and its CRD present%s%s\n' \
    "${D}" "${CONTEXT}" "${leftover:+, removed${leftover%,}}" "${N}"

  step "1. Nexus registers its services with TLM as ServiceBlueprints"
  run kubectl get serviceblueprints
  n="$(k get serviceblueprints --no-headers | wc -l)"
  say "${n} blueprints: TLM deploys each one into every Tenant it applies to"
  pause

  step "2. A tenant is one custom resource"
  doc="apiVersion: tlm.quantaspace.com/v1alpha1
kind: Tenant
metadata:
  name: ${TENANT}
spec:
  displayName: Demo
  subdomain: ${TENANT}
  admin:
    firstName: Demo
    lastName: Admin
    email: ${ADMIN_EMAIL}"
  show "kubectl apply -f - <<'EOF'"
  printf '%s\nEOF\n' "${doc}"
  k apply -f - <<<"${doc}" || die "kubectl apply failed"
  t0=${SECONDS}
  pause

  step "3. TLM provisions it: namespace, certificates, data stores, every service, routes"
  show "kubectl get tenant ${TENANT} -w   # we print each phase change"
  follow "${WAIT}" tenant_ready "${t0}" || die "Tenant ${TENANT} was not Ready within ${WAIT}s"
  run kubectl get tenant "${TENANT}"
  ok "Tenant ${TENANT} is Ready after $((SECONDS - t0))s"
  pause

  step "4. Each service answers on its own paths; search does not exist yet"
  get_until /channels 401 workspace || die "GET /channels did not reach the workspace service"
  say "(every service refuses an anonymous call, and names itself)"
  get_until /search 404 envoy || die "GET /search was routed before search was registered"
  pause

  step "5. The admin signs in with the link from the welcome email"
  until_ok 120 invitation_sent || die "Tenant ${TENANT} sent no welcome email within 120s"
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
  show "curl -s -H \"Authorization: Bearer \$JWT\" --json '{\"name\":\"launch\"}' https://${HOST}/channels"
  call POST /channels "${PRIV}/channel.json" auth
  [[ "${GET_CODE}" == 201 ]] || die "POST /channels answered ${GET_CODE}"
  answer
  body 200
  cid="$(jq -r .id "${BODY}")"
  show "curl -sN -H \"Authorization: Bearer \$JWT\" wss://${HOST}/ws > ws.out &"
  private "${PRIV}/ws.out"
  curl -sN --http1.1 --max-time 60 -H "@${AUTH}" --cacert "${CA}" --resolve "${HOST}:443:127.0.0.1" -D "${PRIV}/ws.h" \
    "wss://${HOST}/ws" >"${PRIV}/ws.out" 2>/dev/null &
  WS_PID=$!
  until_ok 10 grep -qE '^HTTP/1\.1 101' "${PRIV}/ws.h" || die "the websocket was not upgraded"
  private "${PRIV}/msg.json"
  jq -cn --arg c "${cid}" '{channelId:$c,text:"hello from the demo"}' >"${PRIV}/msg.json"
  show "curl -s -H \"Authorization: Bearer \$JWT\" --json '{\"channelId\":\"${cid}\",\"text\":\"hello from the demo\"}' https://${HOST}/messages"
  call POST /messages "${PRIV}/msg.json" auth
  [[ "${GET_CODE}" == 201 ]] || die "POST /messages answered ${GET_CODE}"
  answer
  mid="$(jq -r .id "${BODY}")"
  show "curl -s -H \"Authorization: Bearer \$JWT\" https://${HOST}/channels/${cid}/messages"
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

  step "7. Nexus adds a search service: one new blueprint, no TLM change"
  show "grep -v '^ *#' ${SEARCH_FILE_SHOWN}   # the blueprint, without its comments"
  grep -v '^ *#' "${SEARCH_FILE}"
  show "kubectl apply --server-side -f ${SEARCH_FILE_SHOWN}"
  k apply --server-side -f "${SEARCH_FILE}" || die "kubectl apply failed"
  t1=${SECONDS}
  show "kubectl get tenant ${TENANT} -w   # until search is one of its services"
  follow "${WAIT}" has_search "${t1}" || die "Tenant ${TENANT} did not get search within ${WAIT}s"
  ok "Tenant ${TENANT} runs search, Ready again after $((SECONDS - t1))s"
  run kubectl get httproutes -n "tenant-${TENANT}"
  get_until "/search?q=hello" 200 search auth || die "GET /search?q=hello did not reach the search service"
  body 200
  say "(search reached through the tenant's new route, and it finds the message)"
  pause

  step "8. Deleting the tenant removes everything TLM created for it"
  show "kubectl delete tenant ${TENANT} --wait=false"
  k delete tenant "${TENANT}" --wait=false || die "kubectl delete failed"
  t2=${SECONDS}
  show "kubectl get tenant ${TENANT} -w   # until it is gone"
  follow "${WAIT}" tenant_gone "${t2}" || die "Tenant ${TENANT} was not gone within ${WAIT}s"
  until_ok 60 namespace_gone || die "namespace tenant-${TENANT} was still there 60s after the Tenant went"
  ok "Tenant ${TENANT} and its namespace are gone after $((SECONDS - t2))s"
  pause

  step "9. Removing the blueprint takes search away again"
  show "kubectl delete -f ${SEARCH_FILE_SHOWN}"
  k delete -f "${SEARCH_FILE}" --wait=false || die "kubectl delete failed"
  until_ok "${WAIT}" no_search_anywhere || die "SearchService objects remain ${WAIT}s after the blueprint went"
  run kubectl get serviceblueprints
  ok "back to $(k get serviceblueprints --no-headers | wc -l) blueprints"

  total=$((SECONDS - START))
  DONE=1
  printf '\n%sdemo finished in %ds%s\n' "${B}" "${total}" "${N}"
  demo_timing_verdict "${total}" || exit 1
  exit 0
}

# Sourced (the e2e self-test reads demo_timing_verdict), nothing runs.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
