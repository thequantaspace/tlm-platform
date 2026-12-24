# shellcheck shell=bash
# Copyright 2026 The TLM Authors
# SPDX-License-Identifier: Apache-2.0
#
# The failover group of hack/tenant-e2e.sh: both operators at three replicas. One replica of each holds the leader
# Lease and reconciles; the others stay Ready, serve the webhook and take over. tenant-e2e.sh sources this file
# after its own helpers, webhooks.sh, bootstrap.sh and hardening.sh, so nothing here runs on its own.
#
# We take a leader down in two ways. "stopped" is a "kubectl delete pod": the leader gets SIGTERM and releases its
# Lease. "crashed" is a SIGKILL of its container, through docker exec on the kind node, and a delete of the pod right
# after it, so the same pod can't restart and lead again: a standby waits for the Lease to expire.
# At the end, and on any exit, both Deployments go back to the replicas they had.

FO_ENS_DEPLOY=tlm-extended-namespace-operator
FO_DEPLOYS=("${OP_DEPLOY}" "${FO_ENS_DEPLOY}")
declare -A FO_LEASE=(["${OP_DEPLOY}"]="${OP_LEASE}" ["${FO_ENS_DEPLOY}"]=extended-namespace.tlm.quantaspace.com)
FO_REPLICAS=3
# The longest takeover we accept. After a crash, a standby waits out the 25s Lease and up to two 4.4s retries.
declare -A FO_LIMIT=([stopped]=15 [crashed]=45)
FO_LABEL=tlm.quantaspace.com/e2e-failover
FO_FULL=e2e-fo-full                # auth, notification and their stores: the admin bootstrap runs
FO_FULL_FEATURES='{"workspace":{"enabled":false},"messaging":{"enabled":false},"realtime-gateway":{"enabled":false}}'
FO_MINI=(e2e-fo-one e2e-fo-crash e2e-fo-last)   # no app service: Ready within seconds
FO_PROBE=e2e-fo-probe              # the Tenant of the webhook probe: always denied, never stored
FO_SCALED=0 FO_T0=0
FO_PROBE_PID="" FO_PROBE_DIR=""    # the running webhook probe, and its directory: "log" and, to end it, "stop"
FO_LOGS=""                         # the directory of the last fo_pod_logs
declare -A FO_BEFORE=()            # deployment -> the replicas it had
declare -A FO_OLD=()               # deployment -> the Lease identity of the leader we took down last
declare -A FO_TOOK=()              # deployment -> seconds until another pod led, empty when none did
FO_TAKEOVERS=()                    # "<deployment> <new leader> <time the old one went down>", for fo_first_reconciles
BS_FIRST[${FO_FULL}]=Rosalind BS_LAST[${FO_FULL}]=Merriweather
PII_NAMES="${PII_NAMES}|Rosalind|Merriweather"

fo_now() { date +%s.%N; }
fo_since() { awk -v a="$1" -v b="$(fo_now)" 'BEGIN { printf "%.1f", b - a }'; }   # <fo_now>: seconds since then
fo_within() { [[ -n "$1" ]] && awk -v t="$1" -v max="$2" 'BEGIN { exit !(t <= max) }'; }   # <seconds, or empty> <limit>
fo_identity() { k -n "${OP_NS}" get lease "$1" -o jsonpath='{.spec.holderIdentity}' 2>/dev/null; }   # <lease>
fo_pods() { k -n "${OP_NS}" get pods -l "app.kubernetes.io/name=$1" -o json; }                      # <deployment>

# JQ_FO_READY: exactly $n Ready pods and none terminating.
JQ_FO_READY='[.items[]|select(any(.metadata.ownerReferences[]?; .kind=="ReplicaSet"))] | length==$n and
  all(.metadata.deletionTimestamp==null and any(.status.conditions[]?; .type=="Ready" and .status=="True"))'
fo_all_ready() { fo_pods "$1" | jq -e --argjson n "$2" "${JQ_FO_READY}" >/dev/null; }   # <deployment> <replicas>
fo_settled() { fo_all_ready "$1" "$2" && leader_settled "app.kubernetes.io/name=$1" "${FO_LEASE[$1]}"; }   # <deployment> <replicas>

# fo_pending: an object that we can read, that isn't Ready and isn't being deleted. A failed read fails, so "still
# provisioning" never passes on an object that is gone.
JQ_FO_PENDING='.metadata.deletionTimestamp==null and ([.status.conditions[]?|select(.type==$type and .status=="True")]|length==0)'
fo_pending() { k get "$1" "$2" -o json 2>/dev/null | jq -e --arg type "$3" "${JQ_FO_PENDING}" >/dev/null; }   # <resource> <name> <Ready condition>
fo_deleting() { tenant_is "$1" '.metadata.deletionTimestamp!=null'; }

# fo_wait <seconds> <command ...>: polls five times a second, so the times we report are not rounded to POLL.
fo_wait() {
  local end=$((SECONDS + $1))
  shift
  until "$@" >/dev/null 2>&1; do ((SECONDS < end)) || return 1; sleep 0.2; done
}

# fo_reconcilers <name> <file ...>: the files whose log has a reconcile line for that Tenant. Both controllers
# name the object they reconcile in "name", with a reconcileID.
fo_reconcilers() {
  local name="$1" f
  shift
  for f in "$@"; do
    jq -R -e -n --arg n "${name}" 'any(inputs|fromjson?; has("reconcileID") and (.Tenant.name // .ExtendedNamespace.name)==$n)' "${f}" >/dev/null &&
      basename "${f}" .log
  done
}
# fo_having <text> <file ...>: the files that hold the text. Every replica logs FO_CANDIDATE when it starts to compete
# for the Lease, so it proves that we read a standby's log. Only a leader logs FO_WORKERS.
fo_having() { local s="$1" f; shift; for f in "$@"; do grep -qF -- "${s}" "${f}" && basename "${f}" .log; done; }
FO_CANDIDATE='Attempting to acquire leader lease' FO_WORKERS='"Starting workers"'

JQ_FO_EPOCH='(.ts|sub("\\.[0-9]+";"")|fromdateiso8601)'   # a log line's time, in whole seconds
# fo_denials <epoch> <file ...>: "<file> <count>" for each log with denials of the probe Tenant after that second.
fo_denials() {
  local since="${1%.*}" f n
  shift
  for f in "$@"; do
    n="$(jq -R -c --arg n "${FO_PROBE}" --argjson s "${since}" \
      'fromjson?|select(.msg=="denied" and .name==$n and '"${JQ_FO_EPOCH}"' > $s)' "${f}" 2>/dev/null | grep -c .)"
    [[ "${n}" -eq 0 ]] || echo "$(basename "${f}" .log) ${n}"
  done
}

# fo_pod_logs <deployment> [pod to leave out]: every other pod's log, one file each, in a new directory FO_LOGS.
fo_pod_logs() {
  local pod
  FO_LOGS="$(mktemp -d "${TMP}/fo-logs.XXXXXX")" || return 1
  for pod in $(fo_pods "$1" | jq -r '.items[]|select(any(.metadata.ownerReferences[]?; .kind=="ReplicaSet"))|.metadata.name'); do
    [[ "${pod}" == "${2:-}" ]] || k -n "${OP_NS}" logs "${pod}" --tail=-1 >"${FO_LOGS}/${pod}.log" 2>/dev/null
  done
}

# fo_only_leader <label> <deployment> [tenant]: of the running pods, only the Lease holder started its controllers,
# and only its log shows reconciles of the Tenant.
fo_only_leader() {
  local leader got n
  wait_until 180 "${FO_REPLICAS} Ready $2 pods" fo_all_ready "$2" "${FO_REPLICAS}"
  fo_pod_logs "$2"
  leader="$(lease_holder "${FO_LEASE[$2]}")"
  n="$(fo_having "${FO_CANDIDATE}" "${FO_LOGS}"/*.log | grep -c .)"
  got="$(fo_having "${FO_WORKERS}" "${FO_LOGS}"/*.log | tr '\n' ' ')"
  note "  Lease ${FO_LEASE[$2]} is held by ${leader:-nobody}; pods with running controllers: ${got:-none}"
  [[ "${n}" -eq "${FO_REPLICAS}" ]]
  check "$1" "$2: all ${FO_REPLICAS} pods' logs show that they compete for the Lease" $? "${n}"
  [[ -n "${leader}" && "${got}" == "${leader} " ]]
  check "$1" "$2: exactly one pod, the Lease holder, runs its controllers" $? "${got}"
  [[ -n "${3:-}" ]] || return 0
  got="$(fo_reconcilers "$3" "${FO_LOGS}"/*.log | tr '\n' ' ')"
  [[ -n "${leader}" && "${got}" == "${leader} " ]]
  check "$1" "$2: only the leader's log shows reconciles of $3" $? "${got}"
}

fo_tenant() { # <label> <name>: creates it; e2e-fo-full with a real admin, the others with no app service
  if [[ "$2" == "${FO_FULL}" ]]; then
    doc "$2.json" "$(bs_tenant_doc "$2" free "${FO_FULL_FEATURES}" | jq -c --arg m "${BS_LABEL}" --arg l "${FO_LABEL}" '.metadata.labels |= (del(.[$m]) + {($l):"true"})')"
  else
    doc "$2.json" "$(tenant_new "$2" "$2" '.spec.features=$min' | jq -c --arg l "${FO_LABEL}" '.metadata.labels={($l):"true"}')"
  fi
  expect_allowed "$1" "create Tenant $2" "k apply --server-side --field-manager=tlm-e2e -f \$M/$2.json"
}

fo_delete_tenants() {
  local t
  k delete tenants -l "${FO_LABEL}=true" --wait=false --ignore-not-found >/dev/null 2>&1
  for t in "${FO_FULL}" "${FO_MINI[@]}"; do wait_until 300 "Tenant ${t} gone" tenant_absent "${t}" || return 1; done
}

# fo_save_logs: both operators' logs, before a pod goes away: for log 8 and for the leak scan of the bootstrap group.
fo_save_logs() {
  save_operator_log
  bs_save_logs "${OP_NS}" "app.kubernetes.io/name=${FO_ENS_DEPLOY}" extended-namespace-operator
}

# fo_container_pid <pod>: "<kind node> <PID on it>" of the pod's manager.
fo_container_pid() {
  local node cid pid
  node="$(k -n "${OP_NS}" get pod "$1" -o jsonpath='{.spec.nodeName}')"
  cid="$(k -n "${OP_NS}" get pod "$1" -o jsonpath='{.status.containerStatuses[0].containerID}')"
  pid="$(docker exec "${node}" crictl inspect "${cid#containerd://}" | jq -r .info.pid)"
  [[ "${pid}" =~ ^[0-9]+$ && "${pid}" -gt 1 ]] && echo "${node} ${pid}"
}

# fo_take_down <label> <stopped|crashed> <deployment ...>: takes these operators' leaders down together. Sets FO_T0
# and FO_OLD. Fails, with a FAIL line, when one of them has no leader or doesn't go down.
fo_take_down() {
  local label="$1" how="$2" d pods=() procs=() proc
  shift 2
  fo_first_reconciles   # the pods we take down now may be the new leaders of an earlier takeover
  fo_save_logs
  for d in "$@"; do
    FO_OLD[$d]="$(fo_identity "${FO_LEASE[$d]}")" FO_TOOK[$d]=""
    [[ -n "${FO_OLD[$d]}" ]] || { check "${label}" "${d} has a leader to take down" 1; return 1; }
    pods+=("${FO_OLD[$d]%_*}")
    [[ "${how}" == crashed ]] || continue
    proc="$(fo_container_pid "${FO_OLD[$d]%_*}")" || { check "${label}" "the manager's PID in ${FO_OLD[$d]%_*}" 1; return 1; }
    procs+=("${proc}")
  done
  FO_T0="$(fo_now)"
  for proc in "${procs[@]}"; do
    cmd "docker exec ${proc% *} kill -9 ${proc#* }" || { check "${label}" "a leading manager was killed" 1; return 1; }
  done
  cmd "k -n ${OP_NS} delete pod ${pods[*]} --wait=false" || { check "${label}" "the leading pods were deleted" 1; return 1; }
}

# fo_await_takeover <label> <stopped|crashed> <when> <deployment ...>: waits until a different pod leads each of
# them, and checks the time against FO_LIMIT.
fo_await_takeover() {
  local label="$1" how="$2" when="$3" d left end=$((SECONDS + 90)) new
  shift 3
  while :; do
    left=0
    for d in "$@"; do
      [[ -z "${FO_TOOK[$d]}" ]] || continue
      if leader_changed "${FO_LEASE[$d]}" "${FO_OLD[$d]%_*}"; then FO_TOOK[$d]="$(fo_since "${FO_T0}")"; else left=1; fi
    done
    ((left == 1 && SECONDS < end)) || break
    sleep 0.2
  done
  for d in "$@"; do
    new="$(lease_holder "${FO_LEASE[$d]}")"
    fo_within "${FO_TOOK[$d]}" "${FO_LIMIT[${how}]}"
    check "${label}" "${d}: another pod leads within ${FO_LIMIT[${how}]}s after the leader ${how} ${when}" $? \
      "${FO_OLD[$d]%_*} -> ${new:-nobody} in ${FO_TOOK[$d]:-more than 90}s"
    [[ -z "${FO_TOOK[$d]}" ]] || FO_TAKEOVERS+=("${d} ${new} ${FO_T0}")
  done
}

# fo_log_age <epoch> <jq condition> < log: whole seconds from then to the first line that meets it.
fo_log_age() { jq -R -n -r --argjson t "${1%.*}" "first(inputs|fromjson?|select($2)|${JQ_FO_EPOCH} - \$t)" 2>/dev/null; }

# fo_first_reconciles: records when each new leader since the last call started its workers and logged its first
# reconcile. A record, not a check: a controller with nothing to change logs no reconcile.
fo_first_reconciles() {
  local x d pod t0 log="${TMP}/fo-new-leader.log" w r
  for x in "${FO_TAKEOVERS[@]}"; do
    read -r d pod t0 <<<"${x}"
    k -n "${OP_NS}" logs "${pod}" --tail=-1 >"${log}" 2>/dev/null
    w="$(fo_log_age "${t0}" '.msg=="Starting workers"' <"${log}")"
    r="$(fo_log_age "${t0}" 'has("reconcileID")' <"${log}")"
    note "  ${d}: the new leader ${pod} started its workers ${w:-?}s and logged its first reconcile ${r:-?}s after the old one went down (to the second)"
  done
  FO_TAKEOVERS=()
}

# The webhook probe: about four dry-run denials a second, one line each, "<epoch> ok" or "<epoch> <error>".
fo_probe_once() {
  local out
  out="$(k create --dry-run=server -f "${M}/fo-unknown.json" 2>&1)"
  if [[ "${out}" == *"no ServiceBlueprint has this name"* ]]; then echo ok; else echo "${out//$'\n'/ }"; fi
}
fo_probe_start() {
  FO_PROBE_DIR="$(mktemp -d "${TMP}/fo-probe.XXXXXX")" || return 1
  : >"${FO_PROBE_DIR}/log"
  ( until [[ -e "${FO_PROBE_DIR}/stop" || ! -d "${FO_PROBE_DIR}" ]]; do printf '%s %s\n' "$(fo_now)" "$(fo_probe_once)" >>"${FO_PROBE_DIR}/log"; sleep 0.1; done ) &
  FO_PROBE_PID=$!
}
fo_probe_stop() {
  [[ -n "${FO_PROBE_PID}" ]] || return 0
  touch "${FO_PROBE_DIR}/stop"
  wait "${FO_PROBE_PID}" 2>/dev/null
  FO_PROBE_PID=""
}
# fo_probe_bad <file>: the answers that were not a denial from the webhook. Fails when there were none at all.
fo_probe_bad() { [[ -s "$1" ]] && awk '$2 != "ok" || NF != 2' "$1"; }
fo_probe_answers() { tail -1 "${FO_PROBE_DIR}/log" | grep -q ' ok$'; }
# fo_probe_streak <line>: the last five answers are denials, and all came after that line of the probe's log.
fo_probe_streak() { [[ "$(tail -n "+$(($1 + 1))" "${FO_PROBE_DIR}/log" | tail -5 | grep -c ' ok$')" -eq 5 ]]; }

# fo_unserved <pod>: the webhook Service has ready endpoints, and that pod isn't one. A missing "ready" means ready.
JQ_FO_UNSERVED='[.items[].endpoints[]?|select(.conditions.ready!=false)|.targetRef.name] | length>0 and all(.!=$pod)'
fo_unserved() {
  k -n "${OP_NS}" get endpointslices -l "kubernetes.io/service-name=${WH_SERVICE}" -o json | jq -e --arg pod "$1" "${JQ_FO_UNSERVED}" >/dev/null
}
# fo_standbys_answer <dead pod>: waits until the Service no longer sends calls to it, then for five good answers in a
# row. 12s in all, so the dead leader still holds its Lease afterwards.
fo_standbys_answer() {
  local end=$((SECONDS + 12)) n
  fo_wait 12 fo_unserved "$1" || return 1
  n="$(grep -c . "${FO_PROBE_DIR}/log")"
  fo_wait $((end - SECONDS)) fo_probe_streak $((n + 1))   # one probe may have started before the Service changed
}

fo_scale() { # <tenant operator replicas> <ExtendedNamespace operator replicas>
  fo_save_logs
  cmd "k -n ${OP_NS} scale deploy/${OP_DEPLOY} --replicas=$1" && cmd "k -n ${OP_NS} scale deploy/${FO_ENS_DEPLOY} --replicas=$2"
}

fo_setup() {
  local t d
  mkdir -p "${M}"
  if [[ -z "${BS_RUN_ID}" ]]; then   # an earlier group did this when one ran
    : >"${BS_VALUES}"
    chmod 600 "${BS_VALUES}"
    BS_RUN_ID="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    for t in $(k get tenants -o json 2>/dev/null | jq -r '.items[].spec.admin.email // empty'); do bs_remember email "${t}"; done
  fi
  bs_remember email "$(bs_admin_email "${FO_FULL}")"
  bs_remember name "${BS_FIRST[${FO_FULL}]}"
  bs_remember name "${BS_LAST[${FO_FULL}]}"
  MINIMAL_FEATURES="$(minimal_features)"
  fo_delete_tenants
  check "setup" "no Tenant of an earlier failover run is left" $? || return 1
  doc fo-unknown.json "$(tenant_new "${FO_PROBE}" "${FO_PROBE}" '.spec.features={"e2e-fo-unknown":{"enabled":true}}')"
  for d in "${FO_DEPLOYS[@]}"; do
    FO_BEFORE[$d]="$(k -n "${OP_NS}" get deploy "${d}" -o jsonpath='{.spec.replicas}')"
    [[ "${FO_BEFORE[$d]}" =~ ^[1-9][0-9]*$ ]] || { check "setup" "${d} runs at least one replica" 1 "${FO_BEFORE[$d]:-unknown}"; return 1; }
  done
}

fo_replicas() {
  ev_open 68-failover-replicas.txt "Three replicas of each operator: one leads, and the webhook answers through a rollout (failover 1, 2, 7)"
  local bad n old d
  fo_setup || return 1

  note "## failover 7: a rollout of the tenant operator at its default replicas, with the webhook probed throughout"
  old="$(operator_pod)"
  fo_save_logs
  fo_probe_start
  cmd "k -n ${OP_NS} rollout restart deploy/${OP_DEPLOY}" && operator_rollout && operator_pod_changed "${old}"
  check "failover 7" "the rollout finished and a new pod leads" $? "${old:-nobody} -> $(operator_pod)"
  sleep 2
  fo_probe_stop
  n="$(grep -c . "${FO_PROBE_DIR}/log")"
  bad="$(fo_probe_bad "${FO_PROBE_DIR}/log")"
  head -20 <<<"${bad}" | redact_pii | tee -a "${EV}"   # "<epoch> <error>"
  [[ "${n}" -ge 10 && -z "${bad}" ]]
  check "failover 7" "the webhook answered every one of ${n} dry-runs during the rollout" $? "$(grep -c . <<<"${bad}") failed"

  note "## failover 1: ${FO_REPLICAS} replicas of both operators"
  FO_SCALED=1
  fo_scale "${FO_REPLICAS}" "${FO_REPLICAS}"
  for d in "${FO_DEPLOYS[@]}"; do
    wait_until 180 "${FO_REPLICAS} Ready ${d} pods and a leader" fo_settled "${d}" "${FO_REPLICAS}"
    check "failover 1" "${d}: all ${FO_REPLICAS} pods are Ready, standbys included, and one of them leads" $? || return 1
  done
  cmd "k -n ${OP_NS} get pods,leases"

  note "## failover 2: a Tenant without app services, with every replica up"
  fo_tenant "failover 2" "${FO_MINI[0]}"
  wait_until 120 "Tenant ${FO_MINI[0]} Ready" tenant_ready "${FO_MINI[0]}"
  check "failover 2" "Tenant ${FO_MINI[0]} is Ready" $?
  for d in "${FO_DEPLOYS[@]}"; do fo_only_leader "failover 2" "${d}" "${FO_MINI[0]}"; done
  return 0
}

# fo_links <tenant>: "<messages> <distinct setup links>" of the welcome emails to its admin. A message without exactly
# one setup link counts as a link of its own, so it can't hide. The tokens go to the redaction registry, nothing is printed.
fo_links() {
  local id n=0 host link links=""
  host="$(tenant_url "$1")"
  host="${host#https://}"
  for id in $(mail_ids "$(bs_admin_email "$1")"); do
    n=$((n + 1))
    link="$(mailpit_api "/api/v1/message/${id}" | jq -r '.Text // ""' | link_from_text "${host%%/*}" "${SETUP_PATH}")"
    [[ -z "${link}" ]] || bs_remember token "$(token_from_link "${link}")"
    links+="${link:-no single link in message ${n}}"$'\n'
  done
  echo "${n} $(sort -u <<<"${links}" | grep -c .)"
}
fo_mailed() { [[ "$(mail_count "$(bs_admin_email "$1")")" =~ ^[1-9] ]]; }

fo_handover() {
  ev_open 68-failover-handover.txt "Leaders stopped and crashed while a Tenant provisions, and stopped while it is cleaned up (failover 3, 4)"
  local t="${FO_FULL}" line n links t0
  note "## failover 3: the ExtendedNamespace operator's leader crashes before the ExtendedNamespace is Ready"
  # An ExtendedNamespace is Ready within a second, too fast to stop a leader in between. A dead leader holds its
  # Lease for 20s or more, so a Tenant created right after the crash gets an ExtendedNamespace that nobody reconciles.
  fo_take_down "failover 3" crashed "${FO_ENS_DEPLOY}" || return 1
  fo_tenant "failover 3" "${t}"
  fo_wait 10 k get extendednamespace "${t}"
  fo_pending extendednamespace "${t}" Ready && [[ "$(fo_identity "${FO_LEASE[${FO_ENS_DEPLOY}]}")" == "${FO_OLD[${FO_ENS_DEPLOY}]}" ]]
  check "failover 3" "ExtendedNamespace ${t} exists and isn't Ready while the dead leader holds the Lease" $? "$(fo_since "${FO_T0}")s after the kill"
  fo_await_takeover "failover 3" crashed "before ExtendedNamespace ${t} is Ready" "${FO_ENS_DEPLOY}"
  wait_until 180 "NamespaceReady on ${t}" tenant_is "${t}" 'any(.status.conditions[]?; .type=="NamespaceReady" and .status=="True")'
  check "failover 3" "the new leader makes it Ready" $?

  note "## failover 3: the same Tenant, both leaders stopped together"
  fo_take_down "failover 3" stopped "${FO_DEPLOYS[@]}" || return 1
  fo_await_takeover "failover 3" stopped "while ${t} is provisioning" "${FO_DEPLOYS[@]}"
  fo_pending tenant "${t}" TenantReady
  check "failover 3" "${t} is still provisioning after both takeovers" $?

  note "## failover 3: the same Tenant, both leaders crash together"
  fo_take_down "failover 3" crashed "${FO_DEPLOYS[@]}" || return 1
  # Only a leader writes the Tenant's status, so what we read now is what the dead leader left.
  fo_pending tenant "${t}" TenantReady
  check "failover 3" "${t} is still provisioning when both leaders crash" $?
  fo_await_takeover "failover 3" crashed "while ${t} is provisioning" "${FO_DEPLOYS[@]}"

  wait_until "${READY_TIMEOUT}" "Tenant ${t} Ready" tenant_ready "${t}"
  check "failover 3" "${t} still reaches Ready" $?
  wait_until 180 "Tenant ${t} invited" tenant_is "${t}" '.status.invitationSent==true'
  check "failover 3" "${t}: the admin is provisioned and invited" $?
  fo_only_leader "failover 3" "${OP_DEPLOY}" "${t}"
  fo_only_leader "failover 3" "${FO_ENS_DEPLOY}"
  line="$(record_pg_users "${t}")"
  [[ "$(awk '{print $1, $NF}' <<<"${line}")" == "1 1" ]]
  check "failover 3" "${t}'s user table holds one account, the admin" $? "count and total: $(awk '{print $1, $NF}' <<<"${line}")"
  # Started here and not by the first $(mail_count ...): a subshell would lose its PID, and nothing would stop it.
  mailpit_pf_start
  check "setup" "Mailpit answers through a port-forward" $?
  wait_until 60 "a welcome email to the admin of ${t}" fo_mailed "${t}"
  read -r n links < <(fo_links "${t}")
  [[ "${n}" -ge 1 && "${links}" -eq 1 ]]
  check "failover 3" "the welcome email arrived with one setup link (at-least-once: a duplicate may only repeat it)" $? "${n} message(s), ${links} link(s)"

  note "## failover 4: both leaders stopped during cleanup"
  t0="$(fo_now)"
  cmd "k delete tenant ${t} --wait=false"
  fo_wait 30 tenant_is "${t}" '.status.phase=="Deleting"'
  check "failover 4" "${t} is Deleting when the leaders go" $?
  fo_take_down "failover 4" stopped "${FO_DEPLOYS[@]}" || return 1
  fo_await_takeover "failover 4" stopped "while ${t} is cleaned up" "${FO_DEPLOYS[@]}"
  # The old leaders no longer reconcile, so a Tenant that still exists is one the new leaders must finish.
  fo_deleting "${t}"
  check "failover 4" "${t} still waits for its cleanup when the new leaders take over" $?
  wait_until 300 "Tenant ${t} gone" tenant_absent "${t}"
  check "failover 4" "the deletion completes" $? "$(fo_since "${t0}")s after the delete"
  absent namespace "tenant-${t}" && absent extendednamespace "${t}"
  check "failover 4" "its namespace and ExtendedNamespace are gone" $?
}

fo_crashes() {
  ev_open 68-failover-crash.txt "Both leaders crash: a standby's webhook answers before anyone leads, then the standbys take over (failover 5)"
  local t="${FO_MINI[1]}" d bad last by log
  for d in "${FO_DEPLOYS[@]}"; do
    wait_until 180 "${FO_REPLICAS} Ready ${d} pods and a leader" fo_settled "${d}" "${FO_REPLICAS}"
    check "failover 5" "${d}: ${FO_REPLICAS} Ready pods and a leader before the crash" $? || return 1
  done
  fo_take_down "failover 5" crashed "${FO_DEPLOYS[@]}" || return 1
  fo_probe_start
  fo_standbys_answer "${FO_OLD[${OP_DEPLOY}]%_*}"
  check "failover 5" "with no leader, the dead pod leaves the webhook Service and the standbys answer five dry-runs in a row" $? "$(fo_since "${FO_T0}")s after the kill"
  fo_tenant "failover 5" "${t}"
  fo_probe_stop
  log="${FO_PROBE_DIR}/log"
  fo_pod_logs "${OP_DEPLOY}" "${FO_OLD[${OP_DEPLOY}]%_*}"
  by="$(fo_denials "${FO_T0}" "${FO_LOGS}"/*.log | tr '\n' ' ')"
  # Read last: while the dead leader still holds the Lease, every pod in FO_LOGS was a standby.
  [[ "$(fo_identity "${OP_LEASE}")" == "${FO_OLD[${OP_DEPLOY}]}" ]]
  check "failover 5" "the dead leader still held the Lease after the probes and the create, so only standbys were left to answer" $? "$(fo_since "${FO_T0}")s after the kill"
  bad="$(fo_probe_bad "${log}")"
  last="$(tail -1 <<<"${bad}" | awk -v a="${FO_T0}" 'NF { printf "%.1f", $1 - a }')"
  fo_probe_answers
  check "failover 5" "the webhook denies an invalid Tenant with no leader" $? \
    "$(grep -c ' ok$' "${log}") of $(grep -c . "${log}") dry-runs answered${last:+; the last failure was ${last}s after the kill}"
  [[ -n "${by}" ]]
  check "failover 5" "a standby's log shows that it denied ${FO_PROBE} after the kill" $? "${by:-none}"
  fo_await_takeover "failover 5" crashed "with every replica up" "${FO_DEPLOYS[@]}"
  wait_until 120 "Tenant ${t} Ready" tenant_ready "${t}"
  check "failover 5" "the Tenant created with no leader is Ready" $?
}

fo_back_to_default() {
  ev_open 68-failover-scale-down.txt "Back to the replicas we found (failover 6)"
  local t="${FO_MINI[2]}" d t0 took
  fo_first_reconciles
  t0="$(fo_now)"
  fo_scale "${FO_BEFORE[${OP_DEPLOY}]}" "${FO_BEFORE[${FO_ENS_DEPLOY}]}" && FO_SCALED=0
  for d in "${FO_DEPLOYS[@]}"; do
    took=""
    fo_wait 120 fo_settled "${d}" "${FO_BEFORE[$d]}" && took="$(fo_since "${t0}")"
    fo_within "${took}" "${FO_LIMIT[crashed]}"
    check "failover 6" "${d}: back at ${FO_BEFORE[$d]} Ready pod(s), and a remaining pod leads within ${FO_LIMIT[crashed]}s" $? "$(lease_holder "${FO_LEASE[$d]}") after ${took:-more than 120}s"
  done
  fo_tenant "failover 6" "${t}"
  wait_until 120 "Tenant ${t} Ready" tenant_ready "${t}"
  check "failover 6" "a new Tenant still reaches Ready" $?
  t0="$(fo_now)"
  fo_delete_tenants
  check "failover 6" "every Tenant of this group is deleted" $? "$(fo_since "${t0}")s"
}

group_failover() {
  if fo_replicas; then
    fo_handover
    fo_crashes   # also when a check above failed: it needs only the replicas
  fi
  if [[ "${FO_SCALED}" -eq 1 ]]; then fo_back_to_default; else fo_delete_tenants; fi
  mailpit_pf_stop
  return 0
}

fo_cleanup() {
  local d
  fo_probe_stop
  [[ "${FO_SCALED}" -eq 1 ]] || return 0
  echo "==> restoring both operators' replicas" >&2
  for d in "${FO_DEPLOYS[@]}"; do k -n "${OP_NS}" scale deploy/"${d}" --replicas="${FO_BEFORE[$d]}" >&2 || true; done
  FO_SCALED=0
}

# fo_self_test: run inside tenant-e2e.sh's self_test, so it uses its t helper and counters.
fo_self_test() {
  local d="${TMP}/st-fo" pods owner='"ownerReferences":[{"kind":"ReplicaSet"}]' up='"phase":"Running","conditions":[{"type":"Ready","status":"True"}]'
  mkdir -p "${d}"
  pods="{\"items\":[{\"metadata\":{\"name\":\"a\",${owner}},\"status\":{${up}}},{\"metadata\":{\"name\":\"b\",${owner}},\"status\":{${up}}},
    {\"metadata\":{\"name\":\"probe\"},\"status\":{\"phase\":\"Running\"}}]}"
  t "JQ_FO_READY: two Ready pods; a probe pod with the label doesn't count" pass jq -e --argjson n 2 "${JQ_FO_READY}" <<<"${pods}"
  t "JQ_FO_READY: one pod short" fail jq -e --argjson n 3 "${JQ_FO_READY}" <<<"${pods}"
  t "JQ_FO_READY: a pod that is not Ready" fail jq -e --argjson n 2 "${JQ_FO_READY}" <<<"$(jq '.items[1].status.conditions[0].status="False"' <<<"${pods}")"
  t "JQ_SETTLED: the leader is a current pod" pass jq -e --arg leader b "${JQ_SETTLED}" <<<"${pods}"
  t "JQ_SETTLED: the leader is no longer a pod" fail jq -e --arg leader gone "${JQ_SETTLED}" <<<"${pods}"
  t "JQ_SETTLED: no leader" fail jq -e --arg leader "" "${JQ_SETTLED}" <<<"${pods}"
  t "JQ_SETTLED: an old pod is still terminating" fail jq -e --arg leader b "${JQ_SETTLED}" <<<"$(jq '.items[0].metadata.deletionTimestamp="2026-12-23T00:00:00Z"' <<<"${pods}")"
  t "operator_instances: a probe pod with the label doesn't count" pass test "$(k() { jq '.items[1].status.containerStatuses=[{restartCount:2}]' <<<"${pods}"; }; operator_instances)" == "a/0 b/2"
  t "lease_holder strips the UUID and keeps the pod name" pass test "$(k() { printf 'op-5f-x_y1_0b1c-2d'; }; lease_holder l)" == "op-5f-x_y1"

  local ST_ID="new_1"   # the Lease's holderIdentity
  t "leader_changed: another pod leads" pass eval '(k() { printf %s "${ST_ID}"; }; leader_changed l old)'
  t "leader_changed: nobody led before, so there is no takeover" fail eval '(k() { printf %s "${ST_ID}"; }; leader_changed l "")'
  t "operator_pod_changed reads the tenant operator's Lease" pass eval '(k() { [[ " $* " == *" ${OP_LEASE} "* ]] && printf %s "${ST_ID}"; }; operator_pod_changed old)'
  ST_ID="old_2"
  t "leader_changed: the same pod leads again with a new UUID" fail eval '(k() { printf %s "${ST_ID}"; }; leader_changed l old)'
  ST_ID=""
  t "leader_changed: nobody leads" fail eval '(k() { printf %s "${ST_ID}"; }; leader_changed l old)'

  # fo_st_takeover <how> <seconds> <identity>: fo_await_takeover's verdict when pod-old led, and the Lease then names
  # that identity after that many seconds.
  fo_st_takeover() {
    ( ST_VERDICT=0 ST_SECONDS="$2" ST_ID="$3"
      check() { [[ "$3" -eq 0 ]] || ST_VERDICT=1; }
      k() { printf '%s' "${ST_ID}"; }
      fo_since() { printf '%s' "${ST_SECONDS}"; }
      sleep() { SECONDS=$((SECONDS + 100)); }
      FO_OLD["${OP_DEPLOY}"]=pod-old_1 FO_TOOK["${OP_DEPLOY}"]=""
      fo_await_takeover st "$1" "in a test" "${OP_DEPLOY}"
      exit "${ST_VERDICT}" )
  }
  t "fo_await_takeover: a clean stop in time" pass fo_st_takeover stopped 14.9 pod-new_1
  t "fo_await_takeover: a clean stop that took too long" fail fo_st_takeover stopped 15.1 pod-new_1
  t "fo_await_takeover: a crash in time" pass fo_st_takeover crashed 44.9 pod-new_1
  t "fo_await_takeover: a crash that took too long" fail fo_st_takeover crashed 45.1 pod-new_1
  t "fo_await_takeover: the same pod leads again" fail fo_st_takeover crashed 5 pod-old_2
  t "fo_await_takeover: nobody leads" fail fo_st_takeover crashed 5 ""

  # fo_st_down <how> <identity>: what fo_take_down did, one word per action: kill, delete or FAIL.
  fo_st_down() {
    ( ST_ID="$2"
      check() { echo FAIL; return 1; }
      fo_first_reconciles() { :; }; fo_save_logs() { :; }
      fo_container_pid() { [[ "$1" == pod-old ]] && echo "node 42"; }
      fo_identity() { printf '%s' "${ST_ID}"; }
      cmd() { case "$1" in "docker exec node kill -9 42") echo kill ;; *" delete pod pod-old --wait=false") echo delete ;; *) echo "unexpected: $1" ;; esac; }
      fo_take_down st "$1" "${OP_DEPLOY}" ) | tr '\n' ' '
  }
  t "fo_take_down: a crash kills the manager, then deletes the pod" pass test "$(fo_st_down crashed pod-old_1)" == "kill delete "
  t "fo_take_down: a clean stop only deletes the pod" pass test "$(fo_st_down stopped pod-old_1)" == "delete "
  t "fo_take_down: no leader is a failure, and nothing is deleted" pass test "$(fo_st_down stopped "")" == "FAIL "
  t "fo_take_down: no PID is a failure, and nothing is deleted" pass test "$(fo_st_down crashed other_1)" == "FAIL "

  local ST_OBJ='{"metadata":{},"status":{}}'
  t "fo_pending: an object without a Ready condition" pass eval '(k() { printf %s "${ST_OBJ}"; }; fo_pending x y Ready)'
  ST_OBJ='{"metadata":{},"status":{"conditions":[{"type":"Ready","status":"True"}]}}'
  t "fo_pending: a Ready object" fail eval '(k() { printf %s "${ST_OBJ}"; }; fo_pending x y Ready)'
  t "fo_pending: an object that isn't there" fail eval '(k() { return 1; }; fo_pending x y Ready)'
  t "fo_deleting: a Tenant that is gone" fail eval '(k() { return 1; }; fo_deleting x)'

  printf '%s\n' '{"msg":"Attempting to acquire leader lease..."}' '{"ts":"2026-12-23T10:00:07Z","msg":"Starting workers"}' \
    '{"ts":"2026-12-23T10:00:09Z","reconcileID":"1","Tenant":{"name":"x"},"msg":"m"}' >"${d}/lead.log"
  printf '%s\n' '{"msg":"Attempting to acquire leader lease..."}' 'not json x' \
    '{"ts":"2026-12-23T10:00:05Z","msg":"denied","name":"'"${FO_PROBE}"'"}' '{"ts":"2026-12-23T10:00:08Z","msg":"denied","name":"other"}' >"${d}/standby.log"
  printf '%s\n' '{"reconcileID":"2","ExtendedNamespace":{"name":"x"},"msg":"m"}' >"${d}/ens.log"
  : >"${d}/unread.log"
  t "fo_having: only the leader has FO_WORKERS" pass test "$(fo_having "${FO_WORKERS}" "${d}/lead.log" "${d}/standby.log")" == lead
  t "fo_having: a log we could not read has no FO_CANDIDATE" pass test "$(fo_having "${FO_CANDIDATE}" "${d}/lead.log" "${d}/standby.log" "${d}/unread.log" | tr '\n' ' ')" == "lead standby "
  t "fo_reconcilers names every log that reconciled the Tenant" pass test "$(fo_reconcilers x "${d}/lead.log" "${d}/standby.log" "${d}/ens.log" | tr '\n' ' ')" == "lead ens "
  t "fo_reconcilers: another Tenant" pass test -z "$(fo_reconcilers y "${d}/lead.log" "${d}/ens.log")"
  local at
  at="$(date -u -d 2026-12-23T10:00:04Z +%s)"
  t "fo_denials: a denial of the probe after the kill" pass test "$(fo_denials "${at}.9" "${d}/lead.log" "${d}/standby.log")" == "standby 1"
  t "fo_denials: only a denial from before the kill" pass test -z "$(fo_denials "$((at + 1)).2" "${d}/lead.log" "${d}/standby.log")"
  t "fo_log_age: the workers' start" pass test "$(fo_log_age "${at}.9" '.msg=="Starting workers"' <"${d}/lead.log")" == 3
  t "fo_log_age: the first reconcile" pass test "$(fo_log_age "${at}.9" 'has("reconcileID")' <"${d}/lead.log")" == 5
  t "fo_log_age: a log without one" pass test -z "$(fo_log_age "${at}.9" 'has("reconcileID")' <"${d}/standby.log")"

  # fo_st_links [text of each message ...]: fo_links' answer for those messages.
  fo_st_links() {
    ( ST_TEXTS=("$@")
      tenant_url() { echo "https://x.example.com"; }
      bs_remember() { :; }
      mail_ids() { seq "${#ST_TEXTS[@]}"; }
      mailpit_api() { jq -cn --arg t "${ST_TEXTS[${1##*/} - 1]}" '{Text:$t}'; }
      fo_links x )
  }
  local l1="Hi https://x.example.com/setup?token=one see https://x.example.com" l2="Hi https://x.example.com/setup?token=two"
  t "fo_links: one email; its other links don't count" pass test "$(fo_st_links "${l1}")" == "1 1"
  t "fo_links: a duplicate with the same link" pass test "$(fo_st_links "${l1}" "${l1}")" == "2 1"
  t "fo_links: a duplicate with another link" pass test "$(fo_st_links "${l1}" "${l2}")" == "2 2"
  t "fo_links: a second email without a link" pass test "$(fo_st_links "${l1}" "no link")" == "2 2"
  t "fo_links: no email" pass test "$(fo_st_links)" == "0 0"

  printf '%s\n' '1.5 ok' '1.7 ok' >"${d}/good"
  printf '%s\n' '1.5 ok' '1.7 Error failed calling webhook' >"${d}/bad"
  : >"${d}/none"
  t "fo_probe_bad: every answer was a denial" pass test -z "$(fo_probe_bad "${d}/good")"
  t "fo_probe_bad: a failed call" pass test -n "$(fo_probe_bad "${d}/bad")"
  t "fo_probe_bad: no answers at all" fail fo_probe_bad "${d}/none"
  t "fo_probe_start and fo_probe_stop: it answers, then it has ended" pass eval \
    '(fo_probe_once() { echo ok; }; fo_probe_start; pid="${FO_PROBE_PID}"; fo_wait 5 fo_probe_answers && fo_probe_stop && ! kill -0 "${pid}")'

  local eps='{"items":[{"endpoints":[{"targetRef":{"name":"dead"},"conditions":{"ready":false}},{"targetRef":{"name":"b"},"conditions":{"ready":true}}]}]}'
  t "JQ_FO_UNSERVED: the dead pod is no longer ready" pass jq -e --arg pod dead "${JQ_FO_UNSERVED}" <<<"${eps}"
  t "JQ_FO_UNSERVED: the dead pod still gets calls" fail jq -e --arg pod b "${JQ_FO_UNSERVED}" <<<"${eps}"
  t "JQ_FO_UNSERVED: no ready endpoint at all" fail jq -e --arg pod dead "${JQ_FO_UNSERVED}" <<<'{"items":[{"endpoints":[]}]}'
  printf '%s\n' '1 ok' '2 Error x' '3 ok' '4 ok' '5 ok' '6 ok' '7 ok' >"${d}/log"
  t "fo_probe_streak: five good answers in a row" pass eval '(FO_PROBE_DIR="${d}"; fo_probe_streak 1)'
  t "fo_probe_streak: older answers don't count" fail eval '(FO_PROBE_DIR="${d}"; fo_probe_streak 3)'
  echo '8 Error x' >>"${d}/log"
  t "fo_probe_streak: a failure among the last five" fail eval '(FO_PROBE_DIR="${d}"; fo_probe_streak 0)'

  # fo_st_group <fo_replicas status> <scaled>: the steps that group_failover runs.
  fo_st_group() {
    ( ST_RC="$1" ST_SCALED="$2"
      fo_replicas() { FO_SCALED="${ST_SCALED}"; return "${ST_RC}"; }
      fo_handover() { echo handover; return 1; }
      fo_crashes() { echo crashes; }; fo_back_to_default() { echo back; }; fo_delete_tenants() { echo delete; }; mailpit_pf_stop() { :; }
      group_failover ) | tr '\n' ' '
  }
  t "group_failover: a failed handover doesn't skip the crashes" pass test "$(fo_st_group 0 1)" == "handover crashes back "
  t "group_failover: without three Ready replicas, only the way back" pass test "$(fo_st_group 1 1)" == "back "
  t "group_failover: nothing scaled, nothing to scale back" pass test "$(fo_st_group 1 0)" == "delete "
  t "fo_cleanup puts both operators' replicas back" pass test "$(
    FO_SCALED=1 FO_PROBE_PID="" FO_BEFORE=(["${OP_DEPLOY}"]=1 ["${FO_ENS_DEPLOY}"]=2)
    k() { echo "$4 $5"; }
    fo_cleanup 2>&1 | grep replicas= | tr '\n' ' ')" == "deploy/${OP_DEPLOY} --replicas=1 deploy/${FO_ENS_DEPLOY} --replicas=2 "

  # A standby that we saved early leads later, and a restarted container starts a new log.
  local got
  got="$(
    TMP="${d}/oplog" OPLOG="${d}/oplog.log" SAVED_PODS="" RUN_START_TS=x
    mkdir -p "${TMP}"
    k() { if [[ "$3" == get ]]; then printf '%s\n' "${ST_LIST}"; else cat "${d}/pod-$4"; fi; }   # a line: pod, restarts, deletionTimestamp
    echo a1 >"${d}/pod-a"; echo b1 >"${d}/pod-b"; ST_LIST=$'a 0\nb 0'
    save_operator_log
    printf '%s\n' b1 b2 >"${d}/pod-b"; ST_LIST='b 0'
    save_operator_log
    echo b3 >"${d}/pod-b"; ST_LIST='b 1'
    save_operator_log
    echo 'unable to retrieve container logs' >"${d}/pod-b"; echo c1 >"${d}/pod-c"
    ST_LIST=$'b 1 2026-12-23T10:00:00Z\nc 0 2026-12-23T10:00:00Z'
    save_operator_log
    tr '\n' ' ' <"${OPLOG}"
  )"
  t "save_operator_log: every pod's lines, each once; a terminating pod keeps its save" pass test "${got}" == "a1 b1 b2 b3 c1 "
  t "absent: the API server says so" pass eval '(k() { :; }; absent tenant x)'
  t "absent: the object is there" fail eval '(k() { echo tenant/x; }; absent tenant x)'
  t "absent: the API server can't be read" fail eval '(k() { return 1; }; absent tenant x)'
  t "tenant_absent: the API server can't be read" fail eval '(k() { return 1; }; tenant_absent x)'
  t "restart_operator: nobody leads, so nothing was restarted" fail eval '(k() { :; }; note() { :; }; restart_operator)'
  t "lease_access lists what RBAC answers for each verb" pass test "$(k() { [[ "$3" == delete ]] && echo no || echo yes; }; lease_access sa ns)" == \
    "get=yes list=yes watch=yes create=yes update=yes patch=yes delete=no"

  fo_self_test_scripts "${d}"
}

# fo_self_test_scripts <dir>: the parts of hack/deploy-operator.sh and hack/platform-check.sh that know the Lease. Each
# case sources the script in a subshell and replaces its k.
fo_self_test_scripts() {
  local d="$1" deploy="${ROOT}/hack/deploy-operator.sh" pcheck="${ROOT}/hack/platform-check.sh"
  st_unelected() { (source "${deploy}"; runs_without_election "$1"); }
  t "deploy: main's operator (--leader-elect=false) runs without election" pass st_unelected $'op 1\n--leader-elect=false\n--x=1'
  t "deploy: an operator without the flag runs without election" pass st_unelected $'op 1\n--x=1'
  t "deploy: a Deployment without arguments runs without election" pass st_unelected 'op 1'
  t "deploy: --leader-elect=true elects" fail st_unelected $'op 1\n--x=1\n--leader-elect=true'
  t "deploy: no Deployment, nothing to stop" fail st_unelected ""

  # st_deploy <live_operator output> [stay|noapply|INT|TERM]: what deploy-operator.sh's main does to the cluster, with
  # the build left out. Besides the old pod there is a Failed pod and a pod that only carries the operator's label. The
  # old pod is there on the first look after the scale. With "stay" it never goes away, with "noapply" the apply fails,
  # and with a signal's name the script gets that signal during the wait. "said" is the message about the restore.
  st_deploy() {
    (
      source "${deploy}"
      ST_LIVE="$1" ST_HOW="${2:-}" ST_LOOKED="$(mktemp "${d}/looked.XXXXXX")" WAIT_TIMEOUT=1s
      build_image() { :; }; content_tag() { echo i; }; render_manifests() { echo m; }; load_image() { :; }
      sleep() { case "${ST_HOW}" in INT | TERM) kill -s "${ST_HOW}" "${BASHPID}" ;; stay) SECONDS=$((SECONDS + 5)) ;; esac; }
      k() {
        case "$*" in
          *"get deploy "*) printf '%s' "${ST_LIVE}" ;;
          *"get pods "*)
            [[ "$*" == *",pod-template-hash "* ]] || echo pod/foreign
            [[ "$*" == *"status.phase!=Failed"* ]] || echo pod/failed
            if [[ -s "${ST_LOOKED}" && "${ST_HOW}" != stay ]]; then echo gone >&3; else echo 1 >"${ST_LOOKED}"; echo pod/old; fi ;;
          *" scale "*) echo "${*: -1}" >&3 ;;
          apply*) echo apply >&3; [[ "${ST_HOW}" != noapply ]] ;;
          *"get configmap"*) return 1 ;;
          *"rollout status"*) [[ -z "$(trap -p EXIT INT TERM HUP)" ]] || echo "trap left" >&3 ;;
        esac
      }
      main extended-namespace
    ) 3>&1 >/dev/null 2>&3 | sed -nE -e 's/^ERROR: .* is back at ([0-9]+) replica.*/said \1/p' -e '/^(--replicas=|gone$|apply$|trap left$)/p' | tr '\n' ' '
  }
  local old=$'op 2\n--leader-elect=false'
  t "deploy: main's operator has no pods left before the apply; a Failed and a foreign pod don't block it" pass \
    test "$(st_deploy "${old}")" == "--replicas=0 gone apply "
  t "deploy: the apply fails, so the replicas come back" pass test "$(st_deploy "${old}" noapply)" == "--replicas=0 gone apply --replicas=2 said 2 "
  t "deploy: Ctrl-C during the wait, so the replicas come back" pass test "$(st_deploy "${old}" INT)" == "--replicas=0 --replicas=2 said 2 "
  t "deploy: SIGTERM during the wait, so the replicas come back" pass test "$(st_deploy "${old}" TERM)" == "--replicas=0 --replicas=2 said 2 "
  t "deploy: the old pod never goes away: no apply, and the replicas come back" pass test "$(st_deploy "${old}" stay)" == "--replicas=0 --replicas=2 said 2 "
  t "deploy: an operator that elects is only applied" pass test "$(st_deploy $'op 1\n--leader-elect=true')" == "apply "
  t "deploy: an operator that elects keeps its replicas when the apply fails" pass test "$(st_deploy $'op 1\n--leader-elect=true' noapply)" == "apply "
  t "deploy: a new cluster is only applied" pass test "$(st_deploy "")" == "apply "
  t "deploy: a Deployment that we can't read stops the deploy" fail eval '(source "${deploy}"; k() { return 1; }; stop_unelected_operator tenant)'

  # st_leader <holder> <seconds since the renewal> <duration>: platform-check's leader check, with pods op-a and op-b.
  st_leader() {
    (
      source "${pcheck}"
      ST_LEASE="$1|$(date -u -d "@$(($(date +%s) - $2))" +%FT%TZ)|$3"
      k() { case "$*" in *lease/*) printf '%s' "${ST_LEASE}" ;; *) printf '%s\n' op-a op-b ;; esac; }
      check_operator_leader op lease
    )
  }
  t "platform-check: a pod leads" pass st_leader op-b_1 2 25
  t "platform-check: the Lease's own duration counts" pass st_leader op-b_1 20 25
  t "platform-check: the Lease expired" fail st_leader op-b_1 40 25
  t "platform-check: the leader released and nobody took over" fail st_leader "" 1 1
  t "platform-check: the holder is no longer a pod" fail st_leader op-c_1 2 25
  t "platform-check: no Lease at all" fail eval '(source "${pcheck}"; k() { echo NotFound; return 1; }; check_operator_leader op lease)'
}
