# shellcheck shell=bash
# Copyright 2026 The TLM Authors
# SPDX-License-Identifier: Apache-2.0
#
# The "finalizer" group of hack/tenant-e2e.sh (finalizer 4 to 22): the deletion cleanup behind the operator's
# finalizer. Every Tenant carries tlm.quantaspace.com/cleanup, also after an upgrade from a release without it. A
# deleted Tenant reports Deleting, its children and namespace go in order, the Helm operators and CloudNativePG
# clear their own finalizers without a retry loop, a stuck child turns into DeletionBlocked, an operator restart
# mid-deletion resumes, a freed subdomain passes to another Tenant, and the deletion metrics and dashboard work.
# tenant-e2e.sh sources this file after hardening.sh and uses the helpers of every file before it
# (bs_tenant_doc, bs_redact, bs_remember, leak_scan, prom_increase, scrape_now, restart_operator, args_with_flag,
# remove_webhook, start_route_watch, ...), so nothing here runs on its own.
#
#   finalizer              every step: f0 (setup), f1 to f7, f9 (teardown)
#   finalizer:<step,...>   only those of f1 to f7; f0 and f9 always run (fin_select_steps)
#
# Each selected step sets up what it needs, so it also runs alone: f2 and f6 delete november themselves when f1
# did not, and f4 blocks oscar's deletion itself when f3 did not. f7 (--cascade=orphan) has its own Tenant, quebec. The group uses its own label (FIN_LABEL, not
# BS_LABEL) and its own Tenants (november, oscar, papa, papa-claim, quebec), with run-generated admins at example.com.
#
# Hygiene, on top of bootstrap.sh's: every admin value is registered in BS_VALUES and every status line goes
# through bs_redact. Raw Tenant watches (they hold spec.admin) stay in the private TMP. The timelines record
# names, times, phases, reasons and finalizers, never a spec or a Secret's data: object lines are built by jq
# from metadata only. Every cluster change (the --deletion-blocked-after flag, the Redis Helm operator scaled to
# 0, the removed webhook configuration, our dummy finalizer, f7's orphaned ExtendedNamespace) and every background sampler is undone by
# fin_cleanup from the EXIT trap.

# ---------------------------------------------------------------------------------------------------
# The contract we test against (the operator's names). Each can be overridden from the environment.

TLM_FINALIZER="${E2E_TLM_FINALIZER:-tlm.quantaspace.com/cleanup}"
ENS_REASON_TERMINATING="${E2E_ENS_REASON_TERMINATING:-Terminating}"   # the ExtendedNamespace's Ready reason while it waits
FIN_REASON_DELETING="${E2E_FIN_REASON_DELETING:-Deleting}"
FIN_REASON_BLOCKED="${E2E_FIN_REASON_BLOCKED:-DeletionBlocked}"
FIN_EV_STARTED="${E2E_FIN_EV_STARTED:-DeletionStarted}"
FIN_EV_BLOCKED="${E2E_FIN_EV_BLOCKED:-DeletionBlocked}"
FIN_EV_DONE="${E2E_FIN_EV_DONE:-DeletionCompleted}"
FIN_M_DURATION="${E2E_FIN_M_DURATION:-tlm_tenant_deletion_duration_seconds}"
FIN_M_DELETING="${E2E_FIN_M_DELETING:-tlm_tenants_deleting}"
FIN_BUCKETS="5 10 30 60 120 300 600 1800 3600"                      # the histogram's finite bounds
FIN_FLAG="${E2E_FIN_FLAG:---deletion-blocked-after}"
FIN_BLOCKED_AFTER="${E2E_FIN_BLOCKED_AFTER:-60s}"                    # f3 patches the flag down to this
FIN_BLOCKED_S=60                                                     # the same, in seconds
FIN_HELM_FINALIZER=helm.sdk.operatorframework.io/uninstall-release   # every child CR carries it
FIN_REDIS_OPERATOR="${E2E_FIN_REDIS_OPERATOR:-nexus-redis-operator}" # in NEXUS_OPERATORS_NS
FIN_TD_SCRIPT="${E2E}/teardown-logs.sh"                  # the finalizer 13 collector (start/finish/stop)
FIN_TD_EVIDENCE=42-teardown-operators.txt                            # finish appends here, after what the file holds
FIN_DASHBOARD="${ROOT}/deploy/platform/observability/dashboards/tlm-deletion.json"
FIN_UPGRADE="${E2E_FIN_UPGRADE:-1}"                  # 0 skips f0's upgrade part (finalizer 5)
FIN_UPGRADE_TENANT="${E2E_FIN_UPGRADE_TENANT:-}"     # default: the first bootstrap Tenant, else T1
FIN_UPGRADE_WAIT="${E2E_FIN_UPGRADE_SECONDS:-360}"   # one resync (5 minutes) plus slack

FIN_LABEL=e2e.tlm.quantaspace.com/finalizer
FIN_KEEP=e2e.tlm.quantaspace.com/keep   # a dummy finalizer on november: finalizer 7, and it holds the Tenant for finalizer 10
FIN_NOV=november FIN_OSC=oscar FIN_PAPA=papa FIN_CLAIM=papa-claim FIN_QUE=quebec
FIN_TENANTS=("${FIN_NOV}" "${FIN_OSC}" "${FIN_PAPA}" "${FIN_CLAIM}" "${FIN_QUE}")
BS_FIRST[${FIN_NOV}]=Ottoline BS_LAST[${FIN_NOV}]=Farquhar
BS_FIRST[${FIN_OSC}]=Barnaby BS_LAST[${FIN_OSC}]=Quillon
BS_FIRST[${FIN_PAPA}]=Cressida BS_LAST[${FIN_PAPA}]=Vandermeer
BS_FIRST[${FIN_CLAIM}]=Leopold BS_LAST[${FIN_CLAIM}]=Ashgrove
BS_FIRST[${FIN_QUE}]=Perpetua BS_LAST[${FIN_QUE}]=Holloway
PII_NAMES="${PII_NAMES}|Ottoline|Farquhar|Barnaby|Quillon|Cressida|Vandermeer|Leopold|Ashgrove|Perpetua|Holloway"

FINALIZER_RAN=0
FIN_STEPS=""        # empty: every step; else " f1 f3 " from fin_select_steps
FIN_T0=0            # after f0's clean slate: the deletion histogram counts from here
FIN_DONE=0          # completed cleanups of our Tenants since FIN_T0 (f6 compares the histogram with it)
FIN_NOV_DELETED=0 FIN_NOV_SERIES=0
FIN_OSC_BLOCKING=0 FIN_OSC_UID=""
FIN_FLAG_PATCHED=0 FIN_ARGS_BACKUP="${TMP}/fin-operator-args.json"
FIN_REDIS_DOWN=0 FIN_REDIS_REPLICAS=""
FIN_WATCH_PID="" FIN_TD_PID="" FIN_TD_DIRS=()
FIN_ORPHAN_LEFT=0   # 1 while f7's orphaned ExtendedNamespace quebec (and its namespace) may still exist
declare -A FIN_TL_PIDS=()   # timeline file -> sampler PID
FIN_EV_FILES=()             # our evidence files, for f9's leak scan

# ---------------------------------------------------------------------------------------------------
# Pure helpers (covered by --self-test)

# fin_select_steps <step,...>: the requested steps of f1 to f7. Fails on anything else.
fin_select_steps() {
  local want=() s sel=" "
  IFS=', ' read -r -a want <<<"$1"
  [[ ${#want[@]} -gt 0 ]] || { echo "finalizer: name at least one step (f1 to f7)" >&2; return 1; }
  for s in "${want[@]}"; do
    [[ " f1 f2 f3 f4 f5 f6 f7 " == *" ${s} "* ]] || { echo "finalizer: no step ${s}; steps: f1 f2 f3 f4 f5 f6 f7 (f0 and f9 always run)" >&2; return 1; }
    [[ "${sel}" == *" ${s} "* ]] || sel+="${s} "
  done
  FIN_STEPS="${sel}"
}
fin_step_on() { [[ -z "${FIN_STEPS}" || "${FIN_STEPS}" == *" $1 "* ]]; }

# fin_tenant_doc <name> <subdomain> <features JSON> [finalizers JSON]: the bootstrap Tenant document (free plan) with
# FIN_LABEL in place of BS_LABEL, the given subdomain and, optionally, finalizers of our own.
fin_tenant_doc() {
  bs_tenant_doc "$1" free "$3" | jq -c --arg m "${BS_LABEL}" --arg h "${FIN_LABEL}" --arg s "$2" --argjson f "${4:-[]}" \
    '.metadata.labels |= (del(.[$m]) + {($h):"true"}) | .spec.subdomain=$s | if ($f|length) > 0 then .metadata.finalizers=$f else . end'
}

# The Tenants that do not carry TLM_FINALIZER exactly once (ignoring Tenants being deleted), from a Tenant list.
JQ_FIN_NOT_ONCE='.items[]|select(.metadata.deletionTimestamp==null)|select(([(.metadata.finalizers // [])[]|select(.==$f)]|length)!=1)|.metadata.name'
fin_count() { jq -r --arg f "$2" '[(.metadata.finalizers // [])[]|select(.==$f)]|length' <<<"$1"; }   # <Tenant JSON> <finalizer>

# watch_first_status_fin <watch file> <finalizer>: the first version of the object in a kubectl -w -o json
# stream that has a status already carries the finalizer.
watch_first_status_fin() {
  jq -s -e --arg f "$2" '[.[]|(.object // .)|select(.status != null)][0] as $o | $o != null and ((($o.metadata.finalizers // [])|index($f)) != null)' "$1" >/dev/null 2>&1
}

# mf_fin_time <Tenant JSON>: when the tenant operator last wrote metadata.finalizers on the main resource (its
# managedFields entry), or nothing.
mf_fin_time() {
  jq -r '[.metadata.managedFields[]?|select(.manager=="tlm-tenant-operator" and ((.subresource // "")=="") and
    (.fieldsV1["f:metadata"]["f:finalizers"] != null))|.time][0] // ""' <<<"$1"
}

# The timeline line formats: "<ISO time> <object> <state ...>", one line per object per sample.
JQ_TL_TENANT='def c($t): ([.status.conditions[]?|select(.type==$t)][0] // {});
  "\($ts) tenant/\(.metadata.name) phase=\(.status.phase // "-") ready=\(c("TenantReady").status // "-")/\(c("TenantReady").reason // "-") ns=\(c("NamespaceReady").status // "-")/\(c("NamespaceReady").reason // "-") ing=\(c("IngressReady").reason // "-") dt=\(.metadata.deletionTimestamp // "-") ours=\([(.metadata.finalizers // [])[]|select(.==$f)]|length) fin=\((.metadata.finalizers // [])|join(",")|if .=="" then "-" else . end) uid=\(.metadata.uid) msg=\(c("TenantReady").message // "-"|gsub("\\s+";" "))"'
JQ_OPTIME='([.metadata.managedFields[]?|select(.manager|startswith("tlm-tenant"))|.time]|max // "-")'
JQ_TL_ENS='def c($t): ([.status.conditions[]?|select(.type==$t)][0] // {});
  "\($ts) extendednamespace/\(.metadata.name) present ready=\(c("Ready").status // "-")/\(c("Ready").reason // "-") dt=\(.metadata.deletionTimestamp // "-") fin=\((.metadata.finalizers // [])|join(",")|if .=="" then "-" else . end) uid=\(.metadata.uid) created=\(.metadata.creationTimestamp) optime=\('"${JQ_OPTIME}"')"'
JQ_TL_NS='"\($ts) namespace/\(.metadata.name) \(.status.phase // "-") dt=\(.metadata.deletionTimestamp // "-")"'
JQ_TL_OBJS='.items[]|"\($ts) objects/\($ns) \(.kind)/\(.metadata.name) created=\(.metadata.creationTimestamp) optime=\('"${JQ_OPTIME}"')"'

tl_state() { sed -E 's/^[^ ]+ [^ ]+ //'; }   # a timeline line without its time and object
# tl_first_at <file> <object> <ERE>: the time of the first line of that object whose state matches.
tl_first_at() { awk -v o="$2" -v re="$3" '$2 == o { s = $0; sub(/^[^ ]+ [^ ]+ /, "", s); if (s ~ re) { print $1; exit } }' "$1"; }
fin_tl_has() { [[ -n "$(tl_first_at "$@")" ]]; }   # <file> <object> <ERE>: the timeline holds such a line
# tl_gone_at <file> <object>: the time of the first "absent" after the object was seen present.
tl_gone_at() { awk -v o="$2" '$2 == o { if ($3 == "absent") { if (seen) { print $1; exit } } else if ($3 != "error") seen = 1 }' "$1"; }
# tl_last_seen <file> <object>: the time of the last sample that saw the object present, before it went absent.
tl_last_seen() { awk -v o="$2" '$2 == o { if ($3 == "absent") { if (t != "") { print t; exit } } else if ($3 != "error") t = $1 }' "$1"; }
# tl_uids <file> <object>: the distinct uid= values of that object.
tl_uids() { awk -v o="$2" '$2 == o { for (i = 3; i <= NF; i++) if (index($i, "uid=") == 1) print substr($i, 5) }' "$1" | sort -u; }
# tl_writes_after <file> <tenant> <ISO time>: the ExtendedNamespace and namespace object lines of that tenant
# that show a tenant-operator write (optime) or a creation after the time.
tl_writes_after() {
  awk -v a="objects/tenant-$2" -v b="extendednamespace/$2" -v t="$3" '$2 == a || $2 == b {
    for (i = 3; i <= NF; i++) if (index($i, "created=") == 1 || index($i, "optime=") == 1) { v = substr($i, index($i, "=") + 1); if (v != "-" && v > t) { print; break } } }' "$1"
}
# tl_all_between <file> <object> <from> <to> <ERE>: that object has at least one line in [from, to), and every
# such line's state matches.
tl_all_between() {
  awk -v o="$2" -v f="$3" -v u="$4" -v re="$5" '$2 == o && $1 >= f && $1 < u { n++; s = $0; sub(/^[^ ]+ [^ ]+ /, "", s); if (s !~ re) bad = 1 }
    END { exit !(n > 0 && !bad) }' "$1"
}
# claim_waited <file> <deletionTimestamp>: every sample of FIN_CLAIM from the holder's delete until the holder's
# last present sample shows SubdomainConflict. The window ends there, not at the first sample that saw the holder
# gone: the sampler reads the holder, then the claimant, each once a second, so in the second the holder goes the
# claimant can already hold the host while the holder's sample still showed it (a gate run: papa present and
# papa-claim RouteAccepted at 05:38:07, papa absent at 05:38:08). In that second the samples cannot order them.
claim_waited() {
  local seen
  seen="$(tl_last_seen "$1" "tenant/${FIN_PAPA}")"
  [[ -n "${seen}" ]] && tl_all_between "$1" "tenant/${FIN_CLAIM}" "$2" "${seen}" '(^| )ing=SubdomainConflict '
}
# tl_changes <file>: each line whose state differs from that object's previous state (objects keyed by name too).
tl_changes() {
  awk '{ k = $2; s = $0; sub(/^[^ ]+ [^ ]+ /, "", s); if ($2 ~ /^objects\//) { k = $2 " " $3; sub(/^[^ ]+ /, "", s) } if (last[k] != s) { print; last[k] = s } }' "$1"
}

# tl_never <file> <object> <ERE>: that object has at least one sample, and no sample's state matches.
tl_never() {
  awk -v o="$2" -v re="$3" '$2 == o { n++; s = $0; sub(/^[^ ]+ [^ ]+ /, "", s); if (s ~ re) bad = 1 } END { exit !(n > 0 && !bad) }' "$1"
}

# An ExtendedNamespace that a Tenant still owns (any ownerReference of kind Tenant), from its JSON.
JQ_TENANT_OWNED='[(.metadata.ownerReferences // [])[]|select(.kind=="Tenant")]|length>0'
# An orphan that stays: present, not being deleted, owned by no Tenant.
JQ_ORPHAN_KEPT='.metadata.deletionTimestamp==null and ([(.metadata.ownerReferences // [])[]|select(.kind=="Tenant")]|length==0)'

# route_ns_max <samples> <host>: the most namespaces whose HTTPRoutes carried the host in any one sample
# (start_route_watch's "<epoch> <ns> <route> <hostnames>" lines, "<epoch> --" after each sample).
route_ns_max() {
  awk -v h="$2" '$2 == "--" { c = 0; for (k in cur) c++; if (c > max) max = c; delete cur; next }
    { m = split($4, hs, ","); for (i = 1; i <= m; i++) if (hs[i] == h) cur[$2] = 1 } END { print max + 0 }' "$1"
}
# route_first <samples> <host> <namespace>: the epoch of the first sample in which that namespace carried the host.
route_first() { awk -v h="$2" -v ns="$3" '$2 == ns { m = split($4, hs, ","); for (i = 1; i <= m; i++) if (hs[i] == h) { print $1; exit } }' "$1"; }

# Events of one Tenant object, by name and UID (events outlive a deleted Tenant, and a same-named one of an earlier
# run has another UID). count is the larger of count and series.count, at least 1.
JQ_FIN_EVENTS='[.items[]|select(.involvedObject.kind=="Tenant" and .involvedObject.name==$t and .involvedObject.uid==$u)|
  {reason, type, count: ([(.count // 0), (.series.count // 0), 1]|max), message}]'
ev_count() { jq -r --arg r "$2" --arg ty "${3:-}" '[.[]|select(.reason==$r and ($ty=="" or .type==$ty))|.count]|add // 0' <<<"$1"; }   # <events JSON> <reason> [type]

dash_exprs() { jq -r '[..|objects|.expr? // empty][]' "$1"; }   # <dashboard file>: every panel query

# les_are_buckets <le ...>: the finite bucket bounds, numerically, are exactly FIN_BUCKETS.
les_are_buckets() {
  [[ "$(printf '%s\n' "$@" | grep -vi inf | sort -g | awk '{ printf "%s%g", (NR > 1 ? " " : ""), $1 }')" == "${FIN_BUCKETS}" ]]
}

# td_verdicts <file> <marker>: "<pass> <fail>" counts of the [teardown] verdict lines after the last marker line.
td_verdicts() {
  awk -v m="$2" 'index($0, m) == 1 { p = 0; f = 0; next } /^PASS \[teardown\]/ { p++ } /^FAIL \[teardown\]/ { f++ } END { print p + 0, f + 0 }' "$1" 2>/dev/null || echo "0 0"
}
FIN_TD_MARKER="# ---- e2e group finalizer: teardown-logs.sh"

# ---------------------------------------------------------------------------------------------------
# Cluster helpers

# fin_ev_append <file> <title>: like ev_open, but appends, for the file the collector also writes.
fin_ev_append() {
  CUR="$1"
  EV="${EVIDENCE_DIR}/$1"
  touch "${EV}"
  [[ " ${FILES[*]} " == *" $1 "* ]] || { FILES+=("$1"); FILE_PASS[$1]=0; FILE_FAIL[$1]=0; }
  note "# $2"
  note "# $(date -u +%FT%TZ) context=${CONTEXT} tlm-platform=$(git_rev "${ROOT}") nexus=$(git_rev "${NEXUS_DIR}")"
}
fin_ev_open() { ev_open "$1" "$2"; FIN_EV_FILES+=("$1"); }

fin_create() { # <label> <name> <subdomain> <features JSON> [finalizers JSON]
  BS_DOC[$2]="$(fin_tenant_doc "$2" "$3" "$4" "${5:-[]}")"
  doc "$2.json" "${BS_DOC[$2]}"
  expect_allowed "$1" "create Tenant $2 (subdomain $3)" "k apply --server-side --field-manager=tlm-e2e -f \$M/$2.json"
}

# fin_get_mf <kubectl get args ...>: the JSON with managedFields. kubectl leaves them out unless asked, and mf_fin_time
# and JQ_OPTIME read nothing else.
fin_get_mf() { k get "$@" --show-managed-fields -o json; }
fin_uid() { k get tenant "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
fin_events() { k get events -A -o json 2>/dev/null | jq -c --arg t "$1" --arg u "$2" "${JQ_FIN_EVENTS}"; }   # <name> <uid>
fin_print_events() { # <name> <uid>: records them, redacted; prints the JSON
  local e
  e="$(fin_events "$1" "$2")"
  printf '$ %s\n' "k get events -A -o json | jq --arg t $1 --arg u $2 \"\${JQ_FIN_EVENTS}\"" >>"${EV}"
  jq -r '.[]|"  \(.type) \(.reason) x\(.count): \(.message)"' <<<"${e}" | bs_redact | tee -a "${EV}" >/dev/null
  printf '%s\n' "${e}"
}
fin_has_event() { [[ "$(ev_count "$(fin_events "$1" "$2")" "$3")" -ge 1 ]]; }   # <name> <uid> <reason>
fin_has_once() { [[ "$(fin_count "$(tenant_json "$1" 2>/dev/null)" "${TLM_FINALIZER}")" == 1 ]]; }
fin_ours_gone() { tenant_is "$1" ".metadata.deletionTimestamp != null and ((.metadata.finalizers // [])|index(\"${TLM_FINALIZER}\")) == null"; }
fin_none_deleting() { [[ "$(k get tenants -o json | jq '[.items[]|select(.metadata.deletionTimestamp != null)]|length')" == 0 ]]; }
fin_all_once() { [[ -z "$(k get tenants -o json | jq -r --arg f "${TLM_FINALIZER}" "${JQ_FIN_NOT_ONCE}")" ]]; }

# fin_gauge <state>: max(tlm_tenants_deleting{state}) as Prometheus has it, or "none" when the series is missing.
fin_gauge() { promq "max(${FIN_M_DELETING}{state=\"$1\"})" 2>/dev/null | jq -r '.data.result[0].value[1] // "none"' 2>/dev/null || echo none; }
fin_gauges_zero() { fin_gauge_is blocked 0 && fin_gauge_is in_progress 0; }
fin_gauge_is() { awk -v a="$(fin_gauge "$1")" -v b="$2" 'BEGIN { exit !(a ~ /^[0-9.]+$/ && a + 0 == b + 0) }'; }

# The timeline sampler: every second, one line per Tenant, its ExtendedNamespace and its namespace, and with
# "objects" each child CR, HTTPRoute, BackendTLSPolicy and Secret of the namespace (metadata only).
fin_obj_kinds() { printf '%s\n' "${BP_RESOURCE[@]}" httproutes.gateway.networking.k8s.io backendtlspolicies.gateway.networking.k8s.io secrets | sort -u | paste -sd, -; }
fin_tl_line() { # <time> <object> <jq filter> <kubectl get args ...>
  local ts="$1" obj="$2" f="$3" j
  shift 3
  if ! j="$(fin_get_mf "$@" --ignore-not-found 2>/dev/null)"; then echo "${ts} ${obj} error"
  elif [[ -z "${j}" ]]; then echo "${ts} ${obj} absent"
  else jq -r --arg ts "${ts}" --arg f "${TLM_FINALIZER}" "${f}" <<<"${j}"; fi
}
fin_tl_sample() { # <tenant> <objects|no>
  local ts kinds
  ts="$(date -u +%FT%TZ)"
  fin_tl_line "${ts}" "tenant/$1" "${JQ_TL_TENANT}" tenant "$1"
  fin_tl_line "${ts}" "extendednamespace/$1" "${JQ_TL_ENS}" extendednamespace "$1"
  fin_tl_line "${ts}" "namespace/tenant-$1" "${JQ_TL_NS}" namespace "tenant-$1"
  if [[ "$2" == objects ]]; then
    kinds="$(fin_obj_kinds)"
    fin_get_mf -n "tenant-$1" "${kinds}" --ignore-not-found 2>/dev/null | jq -r --arg ts "${ts}" --arg ns "tenant-$1" "${JQ_TL_OBJS}" 2>/dev/null
  fi
}
fin_tl_start() { # <file> <objects|no> <tenant ...>
  local f="$1" o="$2" t
  shift 2
  : >"${f}"
  touch "${f}.on"
  (
    while [[ -e "${f}.on" ]]; do
      for t in "$@"; do fin_tl_sample "${t}" "${o}"; done
      sleep 1
    done >>"${f}" 2>/dev/null
  ) &
  FIN_TL_PIDS[${f}]=$!
  printf '$ %s\n' "(every 1s) fin_tl_sample <$*> >> $(basename "${f}")   # the timeline below; metadata and conditions only" >>"${EV}"
}
fin_tl_stop() { # <file>: ends that sampler after its current sample
  local p="${FIN_TL_PIDS[$1]:-}" i
  rm -f "$1.on"
  [[ -n "${p}" ]] || return 0
  for i in $(seq 50); do kill -0 "${p}" 2>/dev/null || break; sleep 0.2; done
  stop_bg "${p}"
  unset 'FIN_TL_PIDS[$1]'
}
fin_tl_stop_all() { local f; for f in "${!FIN_TL_PIDS[@]}"; do fin_tl_stop "${f}"; done; }
fin_tl_print() { # <file>: the state changes, redacted, into the evidence
  note "## timeline ($(basename "$1"), state changes only; ISO time, object, state)"
  tl_changes "$1" | bs_redact | tee -a "${EV}" >/dev/null
}

# The finalizer 13 collector (hack/e2e/teardown-logs.sh): start before the delete, finish after.
fin_td_dir() { echo "${TMP}/fin-teardown-$1"; }
fin_td_start() { # <tenant>
  local w
  w="$(fin_td_dir "$1")"
  rm -rf "${w}"
  mkdir -p "${w}"
  FIN_TD_DIRS+=("${w}")
  printf '%s for tenant-%s, %s\n' "${FIN_TD_MARKER}" "$1" "$(date -u +%FT%TZ)" >>"${EVIDENCE_DIR}/${FIN_TD_EVIDENCE}"
  printf '$ %s\n' "hack/e2e/teardown-logs.sh start tenant-$1 \$TMP/fin-teardown-$1" >>"${EV}"
  [[ -x "${FIN_TD_SCRIPT}" ]] || { note "  ${FIN_TD_SCRIPT} is missing or not executable"; return 1; }
  KUBE_CONTEXT="${CONTEXT}" NEXUS_NAMESPACE="${NEXUS_OPERATORS_NS}" "${FIN_TD_SCRIPT}" start "tenant-$1" "${w}" >"${w}.start.log" 2>&1
  note "  $(tail -1 "${w}.start.log")"
}
fin_td_finish() { # <tenant> [bg]: finish appends its timeline, excerpts and verdicts to FIN_TD_EVIDENCE; rc in <dir>/rc
  local w
  w="$(fin_td_dir "$1")"
  printf '$ %s\n' "hack/e2e/teardown-logs.sh finish tenant-$1 \$TMP/fin-teardown-$1 ${FIN_TD_EVIDENCE} > \$TMP/fin-teardown-$1/collect.log 2>&1${2:+ &}" >>"${EV}"
  if [[ "${2:-}" == bg ]]; then
    ( KUBE_CONTEXT="${CONTEXT}" NEXUS_NAMESPACE="${NEXUS_OPERATORS_NS}" "${FIN_TD_SCRIPT}" finish "tenant-$1" "${w}" "${EVIDENCE_DIR}/${FIN_TD_EVIDENCE}" >"${w}/collect.log" 2>&1
      echo $? >"${w}/rc" ) &
    FIN_TD_PID=$!
  else
    KUBE_CONTEXT="${CONTEXT}" NEXUS_NAMESPACE="${NEXUS_OPERATORS_NS}" "${FIN_TD_SCRIPT}" finish "tenant-$1" "${w}" "${EVIDENCE_DIR}/${FIN_TD_EVIDENCE}" >"${w}/collect.log" 2>&1
    echo $? >"${w}/rc"
  fi
}
fin_td_wait() { [[ -n "${FIN_TD_PID}" ]] || return 0; wait "${FIN_TD_PID}" 2>/dev/null; FIN_TD_PID=""; }

# The operator's --deletion-blocked-after, patched for f3 and f4 and put back by fin_flag_restore (and the EXIT trap).
# Each rollout replaces the operator pod, so we wait for a scrape first: the histogram's samples so far are kept.
fin_flag_patch() { # <duration>
  local i args
  i="$(manager_index)"
  [[ "${i}" =~ ^[0-9]+$ ]] || return 1
  if [[ "${FIN_FLAG_PATCHED}" -eq 0 ]]; then
    k -n "${OP_NS}" get deploy "${OP_DEPLOY}" -o json | jq -c ".spec.template.spec.containers[${i}].args" >"${FIN_ARGS_BACKUP}"
    jq -e 'type=="array"' "${FIN_ARGS_BACKUP}" >/dev/null || return 1
  fi
  args="$(args_with_flag "$(cat "${FIN_ARGS_BACKUP}")" "${FIN_FLAG}" "$1")"
  scrape_now operator
  save_operator_log
  FIN_FLAG_PATCHED=1
  cmd "k -n ${OP_NS} patch deploy ${OP_DEPLOY} --type=json -p '[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/${i}/args\",\"value\":${args}}]'" &&
    cmd "k -n ${OP_NS} rollout status deploy/${OP_DEPLOY} --timeout=180s" && wait_until 180 "the tenant operator Available" operator_available
}
fin_flag_restore() {
  [[ "${FIN_FLAG_PATCHED}" -eq 1 && -s "${FIN_ARGS_BACKUP}" ]] || return 0
  local i
  i="$(manager_index)"
  scrape_now operator
  save_operator_log
  cmd "k -n ${OP_NS} patch deploy ${OP_DEPLOY} --type=json -p '[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/${i}/args\",\"value\":$(cat "${FIN_ARGS_BACKUP}")}]'" || return 1
  FIN_FLAG_PATCHED=0
  cmd "k -n ${OP_NS} rollout status deploy/${OP_DEPLOY} --timeout=180s"
}

fin_redis_op_down() {
  FIN_REDIS_REPLICAS="$(k -n "${NEXUS_OPERATORS_NS}" get deploy "${FIN_REDIS_OPERATOR}" -o jsonpath='{.spec.replicas}')"
  [[ "${FIN_REDIS_REPLICAS}" =~ ^[0-9]+$ ]] || return 1
  FIN_REDIS_DOWN=1
  cmd "k -n ${NEXUS_OPERATORS_NS} scale deploy/${FIN_REDIS_OPERATOR} --replicas=0" &&
    wait_until 120 "${FIN_REDIS_OPERATOR} at 0 pods" bash -c "[[ -z \"\$(kubectl --context ${CONTEXT} -n ${NEXUS_OPERATORS_NS} get pods -l app.kubernetes.io/name=${FIN_REDIS_OPERATOR} -o name)\" ]]"
}
fin_redis_op_up() {
  [[ "${FIN_REDIS_DOWN}" -eq 1 ]] || return 0
  cmd "k -n ${NEXUS_OPERATORS_NS} scale deploy/${FIN_REDIS_OPERATOR} --replicas=${FIN_REDIS_REPLICAS}" &&
    cmd "k -n ${NEXUS_OPERATORS_NS} rollout status deploy/${FIN_REDIS_OPERATOR} --timeout=180s" || return 1
  FIN_REDIS_DOWN=0
}

# fin_release_keep <tenant>: removes only FIN_KEEP (a JSON patch with a test on its index).
fin_release_keep() {
  local p
  p="$(finalizer_remove_patch "$(tenant_json "$1" 2>/dev/null)" "${FIN_KEEP}")"
  [[ -n "${p}" ]] || return 0
  cmd "k patch tenant $1 --type=json -p '${p}'"
}

# fin_delete_ours: every Tenant with FIN_LABEL deleted, our dummy finalizer released, the Tenants and namespaces gone.
fin_delete_ours() {
  local names n rc=0
  names="$(k get tenants -l "${FIN_LABEL}=true" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)"
  [[ -n "${names}" ]] || return 0
  cmd "k delete tenants -l ${FIN_LABEL}=true --wait=false"
  for n in ${names}; do fin_release_keep "${n}"; done
  for n in ${names}; do
    wait_until 300 "Tenant ${n} gone" tenant_absent "${n}" || rc=1
    wait_until 60 "namespace tenant-${n} gone" bash -c "! kubectl --context ${CONTEXT} get namespace tenant-${n} >/dev/null 2>&1" || rc=1
  done
  return "${rc}"
}

# fin_orphan_cleanup: deletes f7's orphaned ExtendedNamespace (its namespace goes with it) and waits for both.
fin_orphan_cleanup() {
  k get extendednamespace "${FIN_QUE}" >/dev/null 2>&1 || ! k get namespace "tenant-${FIN_QUE}" >/dev/null 2>&1 || { FIN_ORPHAN_LEFT=1; }
  if k get extendednamespace "${FIN_QUE}" >/dev/null 2>&1; then
    FIN_ORPHAN_LEFT=1
    cmd "k delete extendednamespace ${FIN_QUE} --wait=false" || return 1
  fi
  [[ "${FIN_ORPHAN_LEFT}" -eq 1 ]] || return 0
  wait_until 120 "ExtendedNamespace ${FIN_QUE} gone" bash -c "! kubectl --context ${CONTEXT} get extendednamespace ${FIN_QUE} >/dev/null 2>&1" &&
    wait_until 300 "namespace tenant-${FIN_QUE} gone" bash -c "! kubectl --context ${CONTEXT} get namespace tenant-${FIN_QUE} >/dev/null 2>&1" || return 1
  FIN_ORPHAN_LEFT=0
}

fin_osc_features() { minimal_features | jq -c 'del(.redis)'; }              # redis only
fin_papa_features() { minimal_features | jq -c 'del(.auth, .postgres)'; }   # auth (its /login route) and postgres

# ---------------------------------------------------------------------------------------------------
# The group

group_finalizer() {
  FINALIZER_RAN=1
  fin_setup || { fin_teardown; return 1; }
  [[ -n "${FIN_STEPS}" ]] && note "finalizer steps:${FIN_STEPS}(f0 and f9 always)"
  fin_step_on f1 && fin_deletion
  fin_step_on f2 && fin_teardown_logs
  fin_step_on f3 && fin_stuck
  fin_step_on f4 && fin_restart
  fin_step_on f5 && fin_handover
  fin_step_on f6 && fin_observability
  fin_step_on f7 && fin_orphan   # after f6: its deletion is not one the histogram must count
  fin_teardown
  return 0
}

# f0: the finalizer on every Tenant, on a fresh one before anything else, and on an upgraded one (finalizer 4, 5, 7).
fin_setup() {
  fin_ev_open 40-finalizer-presence.txt "The finalizer ${TLM_FINALIZER}: on every Tenant once, on a new Tenant before its ExtendedNamespace, added on upgrade (finalizer 4, 5, 7)"
  local t j bad mf ens_ct
  mkdir -p "${M}"
  if [[ -z "${BS_RUN_ID}" ]]; then   # bs_setup or hd_setup did this when the bootstrap or hardening group ran first
    : >"${BS_VALUES}"
    chmod 600 "${BS_VALUES}"
    mkdir -p "${BS_LOGS}" && chmod 700 "${BS_LOGS}"
    BS_RUN_ID="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    for t in $(k get tenants -o json 2>/dev/null | jq -r '.items[].spec.admin.email // empty'); do bs_remember email "${t}"; done
  fi
  [[ -n "${MINIMAL_FEATURES}" && "${MINIMAL_FEATURES}" != '{}' ]] || MINIMAL_FEATURES="$(minimal_features)"
  extract_ca || { check "setup" "root CA extracted" 1; return 1; }
  for t in "${FIN_TENANTS[@]}"; do
    bs_remember email "$(bs_admin_email "${t}")"
    bs_remember name "${BS_FIRST[${t}]}"
    bs_remember name "${BS_LAST[${t}]}"
  done
  note "run id ${BS_RUN_ID}; Tenants ${FIN_TENANTS[*]} (label ${FIN_LABEL}); admins <tenant>-admin-<run id> at example.com"

  note "## a clean slate: our Tenants of an earlier run"
  fin_delete_ours && fin_orphan_cleanup
  check "setup" "no Tenant of an earlier run of this group is left, nor f7's orphaned ExtendedNamespace" $?
  # f6 counts the histogram's rise from the last scrape at or before FIN_T0. A cleanup that finished just before
  # this group (an earlier group's teardown) but after that scrape would count as ours, so we wait for a scrape
  # first, and we wait for any other Tenant's deletion to finish, since its observation would land in the window.
  wait_until 300 "no Tenant being deleted" fin_none_deleting
  check "setup" "no Tenant is being deleted when the group starts (its cleanup would count in f6's window)" $?
  scrape_now operator
  FIN_T0="$(date -u +%s)" FIN_DONE=0

  note "## finalizer 4, 5: every existing Tenant carries ${TLM_FINALIZER} exactly once"
  printf '$ %s\n' "k get tenants -o json | jq -r --arg f ${TLM_FINALIZER} \"\${JQ_FIN_NOT_ONCE}\"   # Tenants without it exactly once" >>"${EV}"
  bad="$(k get tenants -o json | jq -r --arg f "${TLM_FINALIZER}" "${JQ_FIN_NOT_ONCE}" | tr '\n' ' ')"
  if [[ -n "${bad}" ]]; then
    note "  not yet: ${bad}(an upgrade from a release without the finalizer: each must gain it within one resync)"
    wait_until "${FIN_UPGRADE_WAIT}" "every Tenant to carry the finalizer once" fin_all_once
  fi
  cmd "k get tenants -o json | jq -r '.items[]|\"\\(.metadata.name) \\(.metadata.finalizers // [])\"'"
  fin_all_once
  check "finalizer 4" "every Tenant not being deleted carries ${TLM_FINALIZER} exactly once" $? "${bad:+were missing it: ${bad}}"

  note "## finalizer 4, 7: a fresh ${FIN_NOV}, with the dummy finalizer ${FIN_KEEP}; the raw watch stays in the private TMP"
  bg_kubectl "${TMP}/fin-nov-watch.json" get tenants --field-selector "metadata.name=${FIN_NOV}" -w --output-watch-events -o json
  FIN_WATCH_PID="${BG_PID}"
  printf '$ %s\n' "kubectl get tenants --field-selector metadata.name=${FIN_NOV} -w --output-watch-events -o json > \$TMP/fin-nov-watch.json &" >>"${EV}"
  sleep 2
  fin_create "finalizer 4" "${FIN_NOV}" "${FIN_NOV}" '{}' "[\"${FIN_KEEP}\"]" || { stop_bg "${FIN_WATCH_PID}"; FIN_WATCH_PID=""; return 1; }
  wait_until "${READY_TIMEOUT}" "Tenant ${FIN_NOV} Ready" tenant_ready "${FIN_NOV}"
  check "setup" "${FIN_NOV} (default free catalog) reaches TenantReady=True" $? || { stop_bg "${FIN_WATCH_PID}"; FIN_WATCH_PID=""; return 1; }
  stop_bg "${FIN_WATCH_PID}"
  FIN_WATCH_PID=""
  printf '$ %s\n' "jq -s '[.[]|.object|select(.status != null)][0].metadata.finalizers' \$TMP/fin-nov-watch.json" >>"${EV}"
  jq -s -c '[.[]|.object|select(.status != null)][0]|{resourceVersion:.metadata.resourceVersion,finalizers:.metadata.finalizers}' "${TMP}/fin-nov-watch.json" 2>&1 | tee -a "${EV}" >/dev/null
  watch_first_status_fin "${TMP}/fin-nov-watch.json" "${TLM_FINALIZER}"
  check "finalizer 4" "the first stored version of ${FIN_NOV} with a status already carries ${TLM_FINALIZER}" $?
  printf '$ %s\n' "k get tenant ${FIN_NOV} --show-managed-fields -o json | jq '<the tlm-tenant-operator entry that owns f:metadata.f:finalizers>'" >>"${EV}"
  j="$(fin_get_mf tenant "${FIN_NOV}")"
  mf="$(mf_fin_time "${j}")"
  ens_ct="$(k get extendednamespace "${FIN_NOV}" -o jsonpath='{.metadata.creationTimestamp}')"
  note "  Tenant created $(jq -r .metadata.creationTimestamp <<<"${j}"); tlm-tenant-operator wrote metadata.finalizers at ${mf:-never}; ExtendedNamespace created ${ens_ct:-never}"
  [[ -n "${mf}" && -n "${ens_ct}" && ! "${mf}" > "${ens_ct}" ]]
  check "finalizer 4" "the operator stored the finalizer no later than the ExtendedNamespace's creation (managedFields time, 1s resolution; the envtest proves the strict order)" $?
  cmd "k get tenant ${FIN_NOV} -o jsonpath='{.metadata.finalizers}{\"\\n\"}'"
  [[ "$(fin_count "${j}" "${TLM_FINALIZER}") $(fin_count "${j}" "${FIN_KEEP}")" == "1 1" ]]
  check "finalizer 7" "adding ${TLM_FINALIZER} kept the dummy ${FIN_KEEP} (each exactly once)" $?
  wait_until "${BOOTSTRAP_TIMEOUT}" "invitationSent on ${FIN_NOV}" tenant_is "${FIN_NOV}" '.status.invitationSent==true'
  jwt_remember "${FIN_NOV}"
  scrape_now operator
  FIN_NOV_SERIES="$(prom_rec "count(tlm_onboarding_steps_total{tenant=\"${FIN_NOV}\"})" 2>/dev/null)"
  counter_rose 0 "${FIN_NOV_SERIES}" 1
  check "setup" "the operator exports tlm_onboarding_steps_total series for ${FIN_NOV} (${FIN_NOV_SERIES}), so f6 can see them go" $?
  fin_upgrade
  return 0
}

# f0's upgrade part (finalizer 5): a settled Tenant without our finalizer gains it within one resync, and nothing else is
# written. We simulate a Tenant from a release without the finalizer by removing only our finalizer: that UPDATE changes no generation or label, so
# the predicate drops it and only the resync brings the Tenant back.
fin_upgrade() {
  local t="${FIN_UPGRADE_TENANT}" p before after t0
  [[ "${FIN_UPGRADE}" == 0 ]] && { note "## finalizer 5 upgrade part skipped (E2E_FIN_UPGRADE=0)"; return 0; }
  [[ -n "${t}" ]] || t="$(k get tenants -l "${BS_LABEL}=true" -o json 2>/dev/null | jq -r '[.items[]|select(.metadata.deletionTimestamp==null)][0].metadata.name // empty')"
  [[ -n "${t}" ]] || t="${T1}"
  note "## finalizer 5: upgrade from a release without the finalizer on ${t}: remove only ${TLM_FINALIZER}, then wait up to ${FIN_UPGRADE_WAIT}s"
  wait_until "${READY_TIMEOUT}" "Tenant ${t} Ready" tenant_ready "${t}" || { check "finalizer 5" "${t} is Ready before the upgrade check" 1; return 0; }
  before="$(snapshot "${t}" | grep -v '^tenant/')"
  p="$(finalizer_remove_patch "$(tenant_json "${t}")" "${TLM_FINALIZER}")"
  [[ -n "${p}" ]] && cmd "k patch tenant ${t} --type=json -p '${p}'" && ! fin_has_once "${t}"
  check "finalizer 5" "${t} no longer carries ${TLM_FINALIZER} (as before the upgrade)" $? || return 0
  t0=${SECONDS}
  wait_until "${FIN_UPGRADE_WAIT}" "${t} to carry ${TLM_FINALIZER} again" fin_has_once "${t}"
  check "finalizer 5" "${t} gains ${TLM_FINALIZER} again within ${FIN_UPGRADE_WAIT}s ($((SECONDS - t0))s; the resync is 5 minutes)" $?
  after="$(snapshot "${t}" | grep -v '^tenant/')"
  note "\$ diff <(snapshot ${t} before | grep -v ^tenant/) <(the same after)"
  diff <(echo "${before}") <(echo "${after}") | tee -a "${EV}"
  [[ -n "${before}" && "${before}" == "${after}" ]]
  check "finalizer 5" "no resourceVersion of ${t}'s ExtendedNamespace, child CRs, HTTPRoutes or BackendTLSPolicies changed ($(grep -c . <<<"${after}") objects)" $?
  tenant_ready "${t}"
  check "finalizer 5" "${t} is still Ready" $?
}

# f1: the deletion of a default free Tenant, sampled every second (finalizer 7 to 12).
fin_deletion() {
  fin_ev_open 41-deletion-timeline.txt "Deleting ${FIN_NOV}: phase Deleting, the foreground ExtendedNamespace, the order of the end, no writes, no hooks (finalizer 7 to 12)"
  local t="${FIN_NOV}" ns="tenant-${FIN_NOV}" tl="${TMP}/fin-tl-${FIN_NOV}" host="${FIN_NOV}.${ROOT_DOMAIN}"
  local uid dt dt_e pvs h0 h1 first ens_fg term ours_gone ns_gone ens_gone writes nobj e left
  tenant_is "${t}" '.metadata.deletionTimestamp==null' || { check "setup" "${t} exists and is not being deleted" 1; return 0; }
  uid="$(fin_uid "${t}")"
  pvs="$(k get pv -o json | jq -r --arg ns "${ns}" '.items[]|select(.spec.claimRef.namespace==$ns)|.metadata.name' | tr '\n' ' ')"
  note "  PersistentVolumes bound to claims in ${ns}: ${pvs:-none}"
  fin_tl_start "${tl}" objects "${t}"
  fin_td_start "${t}"
  sleep 2
  cmd "k delete tenant ${t} --wait=false"
  dt="$(k get tenant "${t}" -o jsonpath='{.metadata.deletionTimestamp}')"
  dt_e="$(epoch "${dt}")"
  fin_td_finish "${t}" bg
  note "  deletionTimestamp ${dt}"
  wait_until 10 "phase Deleting with TenantReady and NamespaceReady False/${FIN_REASON_DELETING}" tenant_is "${t}" \
    "def c(\$t): [.status.conditions[]?|select(.type==\$t)][0]; .status.phase==\"Deleting\" and c(\"TenantReady\").status==\"False\" and c(\"TenantReady\").reason==\"${FIN_REASON_DELETING}\" and c(\"NamespaceReady\").status==\"False\" and c(\"NamespaceReady\").reason==\"${FIN_REASON_DELETING}\" and ((c(\"NamespaceReady\").message // \"\")|length>0)"
  check "finalizer 8" "within 10s: phase Deleting, TenantReady False/${FIN_REASON_DELETING}, NamespaceReady False/${FIN_REASON_DELETING} with the ExtendedNamespace's message" $?
  bs_status "${t}"
  printf '$ %s\n' "k get tenant ${t} -o json | jq '<NamespaceReady message>'" >>"${EV}"
  cond "${t}" NamespaceReady message | bs_redact | sed 's/^/  NamespaceReady: /' | tee -a "${EV}" >/dev/null
  scrape_now operator
  h0="$(prom_rec "sum(tlm_onboarding_steps_total{tenant=\"${t}\"})" 2>/dev/null)"
  wait_until 300 "${TLM_FINALIZER} to leave ${t}" fin_ours_gone "${t}"
  check "finalizer 12" "the cleanup finished: ${TLM_FINALIZER} left ${t} within 300s of the delete ($(($(date -u +%s) - dt_e))s)" $?
  scrape_now operator
  h1="$(prom_rec "sum(tlm_onboarding_steps_total{tenant=\"${t}\"})" 2>/dev/null)"
  sleep 2
  fin_tl_stop "${tl}"
  cmd "k get tenant ${t} -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}{\"\\n\"}'"
  tenant_is "${t}" ".metadata.finalizers==[\"${FIN_KEEP}\"]"
  check "finalizer 7" "removing ${TLM_FINALIZER} kept the dummy ${FIN_KEEP}: it is the only finalizer left" $?
  [[ -n "${h0}" && "${h0}" == "${h1}" ]]
  check "finalizer 10" "no onboarding hook call after the delete: sum(tlm_onboarding_steps_total{tenant=\"${t}\"}) ${h0} -> ${h1} (the envtest covers the instant of the delete)" $?

  fin_tl_print "${tl}"
  first="$(tl_first_at "${tl}" "tenant/${t}" "^phase=Deleting ready=False/${FIN_REASON_DELETING} ")"
  note "  first phase=Deleting sample: ${first:-none}, $(($(epoch "${first}") - dt_e))s after the deletionTimestamp"
  [[ -n "${first}" ]] && (($(epoch "${first}") - dt_e <= 10))
  check "finalizer 8" "the timeline shows phase Deleting and TenantReady ${FIN_REASON_DELETING} within 10s" $?
  ens_fg="$(tl_first_at "${tl}" "extendednamespace/${t}" 'dt=[0-9][^ ]* fin=([^ ]*,)?foregroundDeletion(,|[ ])')"
  [[ -n "${ens_fg}" ]]
  check "finalizer 9" "the ExtendedNamespace is deleted in the foreground: deletionTimestamp and foregroundDeletion at ${ens_fg:-never} (the UID precondition is the envtest's)" $?
  term="$(tl_first_at "${tl}" "extendednamespace/${t}" "ready=False/${ENS_REASON_TERMINATING} ")"
  [[ -n "${term}" ]]
  check "finalizer 15" "the ExtendedNamespace reports Ready=False/${ENS_REASON_TERMINATING} while it waits (${term:-never})" $?
  term="$(tl_first_at "${tl}" "namespace/${ns}" '^Terminating ')"
  [[ -n "${term}" ]]
  check "finalizer 11" "namespace ${ns} is Terminating (${term:-never})" $?
  ours_gone="$(tl_first_at "${tl}" "tenant/${t}" 'dt=[0-9][^ ]* ours=0 ')"
  ns_gone="$(tl_gone_at "${tl}" "namespace/${ns}")"
  ens_gone="$(tl_gone_at "${tl}" "extendednamespace/${t}")"
  note "  namespace gone ${ns_gone:-never}; ExtendedNamespace gone ${ens_gone:-never}; ${TLM_FINALIZER} removed ${ours_gone:-never}"
  [[ -n "${ours_gone}" && -n "${ns_gone}" && -n "${ens_gone}" && ! "${ns_gone}" > "${ours_gone}" && ! "${ens_gone}" > "${ours_gone}" ]]
  check "finalizer 11" "our finalizer went only after the namespace and the ExtendedNamespace were both gone" $?
  nobj="$(awk -v o="objects/${ns}" '$2 == o' "${tl}" | awk '{print $3}' | sort -u | grep -c .)"
  writes="$(tl_writes_after "${tl}" "${t}" "${dt}")"
  note "  objects sampled in ${ns} after the delete: ${nobj}; writes or creations after ${dt}: $(grep -c . <<<"${writes}")"
  [[ -n "${writes}" ]] && bs_note "${writes}"
  [[ "${nobj}" -gt 0 && -z "${writes}" ]]
  check "finalizer 10" "after the deletionTimestamp the operator wrote no ExtendedNamespace, child CR, route or Secret, and created none (managedFields times of tlm-tenant-* managers)" $?

  note "## finalizer 12: everything of ${t} is gone, then its PersistentVolumes"
  fin_release_keep "${t}"
  wait_until 60 "Tenant ${t} gone" tenant_absent "${t}"
  FIN_NOV_DELETED=1 FIN_DONE=$((FIN_DONE + 1))
  left="$(k get httproutes.gateway.networking.k8s.io -A -o json | jq -r --arg h "${host}" '.items[]|select((.spec.hostnames // [])|index($h))|"\(.metadata.namespace)/\(.metadata.name)"' | tr '\n' ' ')"
  tenant_absent "${t}" && ! k get extendednamespace "${t}" >/dev/null 2>&1 && ! k get namespace "${ns}" >/dev/null 2>&1 && [[ -z "${left}" ]]
  check "finalizer 12" "no Tenant, ExtendedNamespace or namespace of ${t}, and no HTTPRoute with ${host} in any namespace" $? "${left}"
  # shellcheck disable=SC2016
  wait_until 120 "the PersistentVolumes of ${ns} to go" bash -c '! kubectl --context "$0" get pv -o json | jq -e --arg ns "$1" "[.items[]|select(.spec.claimRef.namespace==\$ns)]|length>0" >/dev/null' "${CONTEXT}" "${ns}"
  local rc=$?
  [[ -n "${pvs}" && "${rc}" -eq 0 ]]
  check "finalizer 12" "the PersistentVolumes of ${ns} (${pvs:-none seen}) are gone within 120s after (StorageClass Delete)" $?
  wait_until 30 "the ${FIN_EV_DONE} event" fin_has_event "${t}" "${uid}" "${FIN_EV_DONE}"
  e="$(fin_print_events "${t}" "${uid}")"
  [[ "$(ev_count "${e}" "${FIN_EV_STARTED}" Normal) $(ev_count "${e}" "${FIN_EV_DONE}" Normal)" == "1 1" ]]
  check "finalizer 8" "exactly one Normal ${FIN_EV_STARTED} and one Normal ${FIN_EV_DONE} event on ${t} (UID ${uid})" $?
}

# f2: the Helm operators' and CloudNativePG's view of november's teardown (finalizer 13), from the collector.
fin_teardown_logs() {
  local w rc p f
  fin_td_wait   # f1's finish, still appending to the file, comes first
  fin_ev_append "${FIN_TD_EVIDENCE}" "finalizer 13 (e2e group finalizer, f2): the collector's verdicts for tenant-${FIN_NOV}"
  if [[ "${FIN_NOV_DELETED}" -eq 0 ]]; then
    note "## f1 did not run: we delete ${FIN_NOV} here, with the collector around it"
    fin_td_start "${FIN_NOV}"
    cmd "k delete tenant ${FIN_NOV} --wait=false"
    fin_td_finish "${FIN_NOV}"
    wait_until 300 "${TLM_FINALIZER} to leave ${FIN_NOV}" fin_ours_gone "${FIN_NOV}"
    fin_release_keep "${FIN_NOV}"
    wait_until 60 "Tenant ${FIN_NOV} gone" tenant_absent "${FIN_NOV}" && FIN_NOV_DELETED=1 FIN_DONE=$((FIN_DONE + 1))
  fi
  fin_td_wait
  w="$(fin_td_dir "${FIN_NOV}")"
  rc="$(cat "${w}/rc" 2>/dev/null || echo none)"
  [[ -s "${w}/collect.log" ]] && note "  collector output: $(head -c 400 "${w}/collect.log" | tr '\n' ' ')"
  read -r p f <<<"$(td_verdicts "${EV}" "${FIN_TD_MARKER}")"
  [[ "${rc}" == 0 && "${p}" -ge 1 && "${f}" -eq 0 ]]
  check "finalizer 13" "teardown-logs.sh finish exited 0 with ${p} PASS and ${f} FAIL object verdicts above (each finalizer cleared; at most 1 other error and a bounded number of terminating-namespace refusals per object; no error after its finalizer cleared)" $? "exit ${rc}"
}

# fin_block_oscar: the flag at FIN_BLOCKED_AFTER, oscar (redis only) Ready, the Redis Helm operator at 0, oscar deleted.
fin_block_oscar() {
  local r="${BP_RESOURCE[redis]:-redisinstances.nexus.quantaspace.com}"
  fin_flag_patch "${FIN_BLOCKED_AFTER}"
  check "setup" "the operator runs with ${FIN_FLAG}=${FIN_BLOCKED_AFTER}" $? || return 1
  k get tenant "${FIN_OSC}" >/dev/null 2>&1 || fin_create "setup" "${FIN_OSC}" "${FIN_OSC}" "$(fin_osc_features)" || return 1
  wait_until "${READY_TIMEOUT}" "Tenant ${FIN_OSC} Ready" tenant_ready "${FIN_OSC}"
  check "setup" "${FIN_OSC} (redis only) reaches TenantReady=True" $? || return 1
  FIN_OSC_UID="$(fin_uid "${FIN_OSC}")"
  FIN_OSC_FINS="$(k -n "tenant-${FIN_OSC}" get "${r}" redis -o jsonpath='{.metadata.finalizers}')"
  cmd "k -n tenant-${FIN_OSC} get ${r} redis -o jsonpath='{.metadata.finalizers}{\"\\n\"}'"
  fin_tl_start "${TMP}/fin-tl-${FIN_OSC}" no "${FIN_OSC}"
  fin_redis_op_down
  check "setup" "${FIN_REDIS_OPERATOR} is at 0 pods" $? || return 1
  cmd "k delete tenant ${FIN_OSC} --wait=false"
  FIN_OSC_BLOCKING=1
}
FIN_OSC_FINS=""
fin_is_blocked() {
  tenant_is "$1" "[.status.conditions[]?|select(.type==\"TenantReady\" and .status==\"False\" and .reason==\"${FIN_REASON_BLOCKED}\" and ((.message // \"\")|contains(\"${FIN_HELM_FINALIZER}\")))]|length==1"
}

# f3: a child finalizer that never clears (finalizer 16).
fin_stuck() {
  fin_ev_open 43-stuck-child.txt "A stuck child: ${FIN_REDIS_OPERATOR} at 0 while ${FIN_OSC} is deleted; ${FIN_REASON_BLOCKED} after ${FIN_BLOCKED_AFTER} (finalizer 16)"
  local dt first e r="${BP_RESOURCE[redis]:-redisinstances.nexus.quantaspace.com}" fins
  fin_block_oscar || return 0
  dt="$(k get tenant "${FIN_OSC}" -o jsonpath='{.metadata.deletionTimestamp}')"
  wait_until 90 "TenantReady ${FIN_REASON_BLOCKED} naming ${FIN_HELM_FINALIZER}" fin_is_blocked "${FIN_OSC}"
  check "finalizer 16" "within 90s of the delete: TenantReady False/${FIN_REASON_BLOCKED}, and the message names ${FIN_HELM_FINALIZER}" $?
  bs_status "${FIN_OSC}"
  # The sampler writes a sample a second or more after it reads it, so the poll above can see the reason before the
  # timeline holds it. We wait for the timeline, then take its first such sample.
  wait_until 15 "the sampler's first ${FIN_REASON_BLOCKED} sample" fin_tl_has "${TMP}/fin-tl-${FIN_OSC}" "tenant/${FIN_OSC}" "ready=False/${FIN_REASON_BLOCKED} "
  first="$(tl_first_at "${TMP}/fin-tl-${FIN_OSC}" "tenant/${FIN_OSC}" "ready=False/${FIN_REASON_BLOCKED} ")"
  note "  deletionTimestamp ${dt}; first ${FIN_REASON_BLOCKED} sample ${first:-none}${first:+ ($(($(epoch "${first}") - $(epoch "${dt}")))s after it)}"
  [[ -n "${first}" ]] && (($(epoch "${first}") - $(epoch "${dt}") >= FIN_BLOCKED_S - 1))
  check "finalizer 16" "${FIN_REASON_BLOCKED} came no earlier than ${FIN_FLAG} (${FIN_BLOCKED_S}s; ${FIN_REASON_DELETING} before it)" $?
  sleep 25   # two more 10s requeues: a repeated Warning would show
  e="$(fin_print_events "${FIN_OSC}" "${FIN_OSC_UID}")"
  [[ "$(ev_count "${e}" "${FIN_EV_BLOCKED}" Warning) $(ev_count "${e}" "${FIN_EV_STARTED}" Normal)" == "1 1" ]]
  check "finalizer 16" "exactly one Warning ${FIN_EV_BLOCKED} and one Normal ${FIN_EV_STARTED} event" $?
  scrape_now operator
  wait_until 120 "${FIN_M_DELETING}{state=\"blocked\"} 1" fin_gauge_is blocked 1
  check "finalizer 16" "${FIN_M_DELETING}{state=\"blocked\"} is 1 (Prometheus: $(fin_gauge blocked))" $?
  fins="$(k -n "tenant-${FIN_OSC}" get "${r}" redis -o jsonpath='{.metadata.finalizers}')"
  note "  RedisInstance finalizers before ${FIN_OSC_FINS}, now ${fins}"
  [[ -n "${fins}" && "${fins}" == "${FIN_OSC_FINS}" && "${fins}" == *"${FIN_HELM_FINALIZER}"* ]]
  check "finalizer 16" "TLM removed no foreign finalizer: the RedisInstance keeps ${FIN_HELM_FINALIZER}" $?
  cmd "k get tenant ${FIN_OSC} -o jsonpath='{.metadata.finalizers}{\"\\n\"}'; k get extendednamespace ${FIN_OSC} -o jsonpath='{.metadata.finalizers} {.metadata.deletionTimestamp}{\"\\n\"}'; k get namespace tenant-${FIN_OSC} -o jsonpath='{.status.phase}{\"\\n\"}'"
  fin_has_once "${FIN_OSC}"
  check "finalizer 16" "${FIN_OSC} stays, with ${TLM_FINALIZER}" $?
}

# f4: an operator restart while oscar is blocked, then the fix (finalizer 16, 17).
fin_restart() {
  fin_ev_open 44-restart-mid-deletion.txt "Operator restart mid-deletion: no repeated event, one ExtendedNamespace UID; the fix completes it (finalizer 16, 17)"
  local e t0 uids tl="${TMP}/fin-tl-${FIN_OSC}"
  if [[ "${FIN_OSC_BLOCKING}" -eq 0 ]]; then
    note "## f3 did not run: we block ${FIN_OSC}'s deletion here"
    fin_block_oscar || return 0
    wait_until 120 "${FIN_OSC} ${FIN_REASON_BLOCKED}" fin_is_blocked "${FIN_OSC}"
    check "setup" "${FIN_OSC} is ${FIN_REASON_BLOCKED}" $? || return 0
  fi
  scrape_now operator   # the histogram's samples so far survive the restart
  restart_operator
  check "finalizer 17" "the tenant operator pod was replaced" $?
  note "  watching ${RESTART_SETTLE}s"
  sleep "${RESTART_SETTLE}"
  e="$(fin_print_events "${FIN_OSC}" "${FIN_OSC_UID}")"
  [[ "$(ev_count "${e}" "${FIN_EV_STARTED}") $(ev_count "${e}" "${FIN_EV_BLOCKED}")" == "1 1" ]]
  check "finalizer 17" "after the restart: still exactly one ${FIN_EV_STARTED} and one ${FIN_EV_BLOCKED}" $?
  fin_is_blocked "${FIN_OSC}" && fin_has_once "${FIN_OSC}"
  check "finalizer 17" "the new manager resumes: ${FIN_OSC} is still ${FIN_REASON_BLOCKED}, with ${TLM_FINALIZER}" $?

  note "## the fix: ${FIN_REDIS_OPERATOR} back"
  fin_redis_op_up
  check "finalizer 16" "${FIN_REDIS_OPERATOR} is back at ${FIN_REDIS_REPLICAS} replicas" $?
  t0=${SECONDS}
  wait_until 300 "Tenant ${FIN_OSC} gone" tenant_absent "${FIN_OSC}"
  check "finalizer 16" "after the fix ${FIN_OSC} is gone within 300s ($((SECONDS - t0))s)" $? && FIN_DONE=$((FIN_DONE + 1))
  FIN_OSC_BLOCKING=0
  sleep 2
  fin_tl_stop "${tl}"
  fin_tl_print "${tl}"
  uids="$(tl_uids "${tl}" "extendednamespace/${FIN_OSC}" | tr '\n' ' ')"
  [[ "$(wc -w <<<"${uids}")" -eq 1 ]]
  check "finalizer 17" "one ExtendedNamespace UID over the whole run: ${uids:-none}" $?
  wait_until 30 "the ${FIN_EV_DONE} event" fin_has_event "${FIN_OSC}" "${FIN_OSC_UID}" "${FIN_EV_DONE}"
  e="$(fin_print_events "${FIN_OSC}" "${FIN_OSC_UID}")"
  [[ "$(ev_count "${e}" "${FIN_EV_STARTED}") $(ev_count "${e}" "${FIN_EV_BLOCKED}") $(ev_count "${e}" "${FIN_EV_DONE}" Normal)" == "1 1 1" ]]
  check "finalizer 17" "the same end state as without the restart: one ${FIN_EV_STARTED}, one ${FIN_EV_BLOCKED}, one ${FIN_EV_DONE}" $?
  scrape_now operator
  wait_until 120 "${FIN_M_DELETING} back to 0" fin_gauges_zero
  check "finalizer 16" "${FIN_M_DELETING} is 0 for blocked and in_progress (Prometheus: $(fin_gauge blocked), $(fin_gauge in_progress))" $?
}

# f5: the host hand-over: the next claimant takes the host once the holder is gone (finalizer 20).
fin_handover() {
  fin_ev_open 45-host-handover.txt "Host hand-over: ${FIN_CLAIM} gets ${FIN_PAPA}'s host only once tenant-${FIN_PAPA} is gone (finalizer 20)"
  local papa_seen host="${FIN_PAPA}.${ROOT_DOMAIN}" rw="${TMP}/fin-routes" tl="${TMP}/fin-tl-${FIN_PAPA}" f uid dt ns_gone ns_seen first max b1 b2 t_req t0
  f="$(fin_papa_features)"
  printf '$ %s\n' "kubectl get httproutes -A -w ... & (every 1s) k get httproutes -A -o json | jq '<epoch ns name hostnames>' > \$TMP/fin-routes.samples" >>"${EV}"
  start_route_watch "${rw}"
  remove_webhook || { stop_route_watch; check "setup" "webhook configuration removed" 1; return 0; }
  fin_create "setup" "${FIN_PAPA}" "${FIN_PAPA}" "${f}"
  sleep 3   # creationTimestamps at least 2s apart: papa is the holder
  fin_create "setup" "${FIN_CLAIM}" "${FIN_PAPA}" "${f}"
  restore_webhook
  check "setup" "the webhook configuration is restored and answers" $?
  wait_until "${READY_TIMEOUT}" "Tenant ${FIN_PAPA} Ready" tenant_ready "${FIN_PAPA}"
  check "setup" "${FIN_PAPA} holds the host and is Ready" $?
  wait_until "${READY_TIMEOUT}" "${FIN_CLAIM} in SubdomainConflict" is_loser "${FIN_CLAIM}" "${FIN_PAPA}" "${FIN_PAPA}"
  check "setup" "${FIN_CLAIM} waits in SubdomainConflict naming ${FIN_PAPA}" $? || { stop_route_watch; return 0; }
  fin_tl_start "${tl}" no "${FIN_PAPA}" "${FIN_CLAIM}"
  uid="$(fin_uid "${FIN_PAPA}")"
  sleep 2
  t0=${SECONDS}
  cmd "k delete tenant ${FIN_PAPA} --wait=false"
  dt="$(k get tenant "${FIN_PAPA}" -o jsonpath='{.metadata.deletionTimestamp}')"
  wait_until 300 "Tenant ${FIN_PAPA} gone" tenant_absent "${FIN_PAPA}"
  check "finalizer 20" "${FIN_PAPA} is cleaned up and gone within 300s ($((SECONDS - t0))s)" $? && FIN_DONE=$((FIN_DONE + 1))
  t0=${SECONDS}
  wait_until 300 "${FIN_CLAIM} Ready" tenant_ready "${FIN_CLAIM}"
  check "finalizer 20" "${FIN_CLAIM} is TenantReady within 300s of the holder's cleanup ($((SECONDS - t0))s)" $?
  sleep 3
  fin_tl_stop "${tl}"
  stop_route_watch
  fin_tl_print "${tl}"
  ns_gone="$(tl_gone_at "${tl}" "namespace/tenant-${FIN_PAPA}")"
  ns_seen="$(tl_last_seen "${tl}" "namespace/tenant-${FIN_PAPA}")"
  papa_seen="$(tl_last_seen "${tl}" "tenant/${FIN_PAPA}")"
  note "  samples with ${host}: $(awk -v h="${host}" '$2 != "--" && $4 ~ h {print $2}' "${rw}.samples" | sort | uniq -c | tr -s ' \n' ' ')"
  max="$(route_ns_max "${rw}.samples" "${host}")"
  [[ "${max}" -eq 1 && -n "$(route_first "${rw}.samples" "${host}" "tenant-${FIN_PAPA}")" ]]
  check "finalizer 20" "at every sample at most one namespace's HTTPRoutes carried ${host} (max ${max}), tenant-${FIN_PAPA}'s first" $?
  first="$(route_first "${rw}.samples" "${host}" "tenant-${FIN_CLAIM}")"
  note "  namespace tenant-${FIN_PAPA} last seen ${ns_seen:-never} ($(epoch "${ns_seen}")), first seen gone ${ns_gone:-never} ($(epoch "${ns_gone}")); first tenant-${FIN_CLAIM} route with ${host} at ${first:-never}"
  # Two independent 1s samplers: the namespace went in (last seen, first seen gone], so the first sample seen gone
  # can trail the route sampler by a second. A route sampled before the namespace's last present sample is a
  # hand-over while it still existed; at the same second the samplers cannot order them.
  [[ -n "${first}" && -n "${ns_gone}" && -n "${ns_seen}" ]] && ((first >= $(epoch "${ns_seen}")))
  check "finalizer 20" "${FIN_CLAIM}'s routes carry the host only once namespace tenant-${FIN_PAPA} is gone (no route sample before its last present sample)" $?
  claim_waited "${tl}" "${dt}"
  check "finalizer 20" "while ${FIN_PAPA} was deleting (${dt} to its last present sample ${papa_seen:-never}), every sample of ${FIN_CLAIM} shows IngressReady SubdomainConflict" $?
  wait_until 90 "the first $(route_want POST /login auth) on ${host}/login" gw_correct "${FIN_PAPA}" POST /login auth
  b1="$(login_count "${FIN_CLAIM}" "$(date -u +%s)")"
  for _ in 1 2 3; do gw "${FIN_PAPA}" POST /login; done
  t_req="$(date -u +%s)"
  b2="$(login_count "${FIN_CLAIM}" "${t_req}")"
  note "  /login $(route_code POST /login auth) counter of ${FIN_CLAIM}: ${b1} -> ${b2}"
  counter_rose "${b1}" "${b2}" 3
  check "finalizer 20" "the gateway answers ${host}/login from tenant-${FIN_CLAIM}" $?
  fin_print_events "${FIN_PAPA}" "${uid}" >/dev/null
}

# f6: the metrics and the dashboard (finalizer 21).
fin_observability() {
  fin_ev_open 46-deletion-observability.txt "Deletion metrics: no onboarding series for a deleted Tenant, the duration histogram, the gauge, the dashboard (finalizer 21)"
  local v q les e n=0 deleting
  if [[ "${FIN_NOV_DELETED}" -eq 0 ]]; then
    note "## f1 did not run: we delete ${FIN_NOV} here"
    cmd "k delete tenant ${FIN_NOV} --wait=false"
    wait_until 300 "${TLM_FINALIZER} to leave ${FIN_NOV}" fin_ours_gone "${FIN_NOV}"
    fin_release_keep "${FIN_NOV}"
    wait_until 60 "Tenant ${FIN_NOV} gone" tenant_absent "${FIN_NOV}" && FIN_NOV_DELETED=1 FIN_DONE=$((FIN_DONE + 1))
  fi
  scrape_now operator
  v="$(prom_rec "count(tlm_onboarding_steps_total{tenant=\"${FIN_NOV}\"})" 2>/dev/null)"
  [[ "${v}" == 0 && "${FIN_NOV_SERIES}" != 0 ]]
  check "finalizer 21" "tlm_onboarding_steps_total has no series for the deleted ${FIN_NOV} in the operator's latest scrape (${FIN_NOV_SERIES} before, ${v} now)" $?
  v="$(prom_increase "${FIN_T0}" "${FIN_M_DURATION}_count")"
  awk -v a="${v}" -v b="${FIN_DONE}" 'BEGIN { exit !(a ~ /^[0-9.]+$/ && a + 0 == b + 0 && b > 0) }'
  check "finalizer 21" "${FIN_M_DURATION}_count rose by ${v} since the group started: the ${FIN_DONE} cleanups we completed" $?
  mapfile -t les < <(promq "count by (le) (${FIN_M_DURATION}_bucket)" 2>/dev/null | jq -r '.data.result[].metric.le')
  note "  buckets: ${les[*]:-none}"
  les_are_buckets "${les[@]}"
  check "finalizer 21" "the histogram's buckets are ${FIN_BUCKETS} and +Inf" $?
  deleting="$(k get tenants -o json | jq --arg f "${TLM_FINALIZER}" '[.items[]|select(.metadata.deletionTimestamp != null and ((.metadata.finalizers // [])|index($f)) != null)]|length')"
  printf '$ %s\n' "promq 'max by (state) (${FIN_M_DELETING})'" >>"${EV}"
  promq "max by (state) (${FIN_M_DELETING})" | jq -r '.data.result[]|"  \(.metric.state) \(.value[1])"' | tee -a "${EV}" >/dev/null
  [[ "${deleting}" == 0 ]] && fin_gauge_is in_progress 0 && fin_gauge_is blocked 0
  check "finalizer 21" "the gauge matches the Tenants being deleted that still carry ${TLM_FINALIZER} (${deleting}): in_progress $(fin_gauge in_progress), blocked $(fin_gauge blocked)" $?
  note "## the dashboard's queries (deploy/platform/observability/dashboards/tlm-deletion.json)"
  while IFS= read -r q; do
    n=$((n + 1))
    printf '$ %s\n' "promq '${q}' | jq '.data.result|length'" >>"${EV}"
    e="$(promq "${q}" 2>/dev/null | jq -r '.data.result|length' 2>/dev/null)"
    note "  ${e:-error}"
    [[ "${e}" =~ ^[0-9]+$ && "${e}" -gt 0 ]]
    check "finalizer 21" "dashboard query ${n} returns data: ${q}" $?
  done < <(dash_exprs "${FIN_DASHBOARD}")
  [[ "${n}" -ge 3 ]]
  check "finalizer 21" "the dashboard has the three panels' queries (${n})" $?
}

# f7: kubectl delete --cascade=orphan (finalizer 14). While the Tenant carries the orphan
# finalizer the operator writes Deleting status and deletes nothing; once the garbage collector has stripped the
# ExtendedNamespace's ownerReference our finalizer goes, and the ExtendedNamespace and its namespace stay.
fin_orphan() {
  fin_ev_open 49-orphan-cascade.txt "--cascade=orphan on ${FIN_QUE}: the Tenant goes, its ExtendedNamespace and namespace stay, never deleted (finalizer 14)"
  local t="${FIN_QUE}" ns="tenant-${FIN_QUE}" tl="${TMP}/fin-tl-${FIN_QUE}" t0 ens
  k get tenant "${t}" >/dev/null 2>&1 || fin_create "setup" "${t}" "${t}" "$(minimal_features)" || return 0
  wait_until "${READY_TIMEOUT}" "Tenant ${t} Ready" tenant_ready "${t}"
  check "setup" "${t} (minimal features) reaches TenantReady=True" $? || return 0
  FIN_ORPHAN_LEFT=1
  cmd "k get extendednamespace ${t} -o jsonpath='{.metadata.ownerReferences}{\"\\n\"}'"
  k get extendednamespace "${t}" -o json | jq -e "${JQ_TENANT_OWNED}" >/dev/null
  check "setup" "ExtendedNamespace ${t} is owned by Tenant ${t} before the delete" $? || return 0
  fin_tl_start "${tl}" no "${t}"
  sleep 2
  t0=${SECONDS}
  cmd "k delete tenant ${t} --cascade=orphan --wait=false"
  wait_until 120 "Tenant ${t} gone" tenant_absent "${t}"
  check "finalizer 14" "Tenant ${t} is gone within 120s of the orphan delete ($((SECONDS - t0))s)" $?
  note "  TenantReady messages while it waited: $(awk -v o="tenant/${t}" '$2 == o && / dt=[0-9]/ { sub(/.* msg=/, ""); print }' "${tl}" | sort -u | bs_redact | paste -sd'|' -)"
  sleep 10   # a late foreground delete of the ExtendedNamespace would show in these samples
  fin_tl_stop "${tl}"
  fin_tl_print "${tl}"
  ens="$(k get extendednamespace "${t}" -o json 2>/dev/null)"
  printf '$ %s
' "k get extendednamespace ${t} -o json | jq '{deletionTimestamp, ownerReferences, finalizers}'" >>"${EV}"
  jq -c '{deletionTimestamp:.metadata.deletionTimestamp,ownerReferences:(.metadata.ownerReferences // []),finalizers:(.metadata.finalizers // [])}' <<<"${ens:-null}" 2>&1 | tee -a "${EV}" >/dev/null
  [[ -n "${ens}" ]] && jq -e "${JQ_ORPHAN_KEPT}" <<<"${ens}" >/dev/null
  check "finalizer 14" "ExtendedNamespace ${t} still exists, with no deletionTimestamp and no Tenant ownerReference" $?
  cmd "k get namespace ${ns} -o jsonpath='{.status.phase} {.metadata.deletionTimestamp}{\"\\n\"}'"
  [[ "$(k get namespace "${ns}" -o jsonpath='{.status.phase}{.metadata.deletionTimestamp}' 2>/dev/null)" == Active ]]
  check "finalizer 14" "namespace ${ns} still exists and is Active" $?
  tl_never "${tl}" "extendednamespace/${t}" '(^absent| dt=[0-9])'
  check "finalizer 14" "in every 1s sample the ExtendedNamespace was present with no deletionTimestamp: the operator never deleted it while the garbage collector orphaned it" $?
  tl_never "${tl}" "namespace/${ns}" '^(absent|Terminating)'
  check "finalizer 14" "in every sample namespace ${ns} was present and not Terminating" $?
  note "## teardown of f7: the orphaned ExtendedNamespace, and with it the namespace"
  fin_orphan_cleanup
  check "setup" "ExtendedNamespace ${t} and namespace ${ns} are deleted and gone" $?
}

# f9: everything of ours deleted and restored; the leak scan over the run's logs, events and timelines (finalizer 22).
fin_teardown() {
  fin_ev_open 47-finalizer-teardown.txt "Teardown: our Tenants deleted, the flag, the Redis operator and the webhook restored; no admin value, token or Secret in the logs, events or status (finalizer 22)"
  local f hits shits files=() d
  fin_tl_stop_all
  [[ -n "${FIN_WATCH_PID}" ]] && { stop_bg "${FIN_WATCH_PID}"; FIN_WATCH_PID=""; }
  fin_td_wait
  [[ -n "${SAMPLER_PID}${WATCH_PID}" ]] && stop_route_watch
  restore_webhook
  fin_redis_op_up
  check "setup" "${FIN_REDIS_OPERATOR} is at its replicas" $?
  fin_flag_restore
  check "setup" "the operator's arguments are back (no ${FIN_FLAG} patch)" $?
  fin_delete_ours && fin_orphan_cleanup
  check "setup" "every Tenant of this group and its namespace are gone, and f7's orphaned ExtendedNamespace" $?

  note "## finalizer 22: the leak scan over the operator log, our Tenants' events, the timelines and the collector's logs"
  mkdir -p "${BS_LOGS}" && chmod 700 "${BS_LOGS}"
  save_operator_log
  cp "${OPLOG}" "${BS_LOGS}/fin-operator-saved.log" 2>/dev/null
  k -n "${OP_NS}" logs -l "${OP_SELECTOR}" --all-containers --since-time="${RUN_START_TS:-1970-01-01T00:00:00Z}" --tail=-1 >"${BS_LOGS}/fin-operator-now.log" 2>&1
  k get events -A -o json 2>/dev/null | jq -c --argjson n "$(printf '%s\n' "${FIN_TENANTS[@]}" | jq -R . | jq -sc .)" \
    '.items[]|select(.involvedObject.kind=="Tenant" and (.involvedObject.name as $x|$n|index($x)))|{name:.involvedObject.name,reason,type,message}' >"${BS_LOGS}/fin-events.json"
  files=("${BS_LOGS}"/fin-*.log "${BS_LOGS}/fin-events.json")
  for f in "${TMP}"/fin-tl-*; do [[ -f "${f}" && "${f}" != *.on ]] && files+=("${f}"); done
  for d in "${FIN_TD_DIRS[@]}"; do for f in "${d}"/logs/*.log "${d}/collect.log"; do [[ -f "${f}" ]] && files+=("${f}"); done; done
  for f in "${FIN_EV_FILES[@]}" "${FIN_TD_EVIDENCE}"; do [[ -f "${EVIDENCE_DIR}/${f}" ]] && files+=("${EVIDENCE_DIR}/${f}"); done
  note "  $(grep -c . "${BS_LOGS}/fin-events.json") events of our Tenants; ${#files[@]} files"
  printf '$ %s\n' "leak_scan <those files>; secret_scan <the same>   # file:line only" >>"${EV}"
  hits="$(leak_scan "${files[@]}" | sed -e "s#^${TMP}/##" -e "s#^${EVIDENCE_DIR}/##")"
  shits="$(secret_scan "${files[@]}" | sed -e "s#^${TMP}/##" -e "s#^${EVIDENCE_DIR}/##")"
  note "  registered values: ${hits:-none}"
  note "  secret-looking: ${shits:-none}"
  [[ -z "${hits}" && -z "${shits}" ]]
  check "finalizer 22" "no admin email or name, JWT value, token or secret-looking content in the operator log, events, timelines, collector logs or our evidence" $?
}

# fin_cleanup: from tenant-e2e.sh's EXIT trap, first of the group cleanups. It stops our samplers, the watch and the
# collector (and its kubectl logs -f followers), puts back the flag, the Redis operator, the webhook and our dummy
# finalizer, and deletes f7's orphaned ExtendedNamespace.
fin_cleanup() {
  local f n d p
  for f in "${!FIN_TL_PIDS[@]}"; do rm -f "${f}.on"; stop_bg "${FIN_TL_PIDS[${f}]}"; done
  FIN_TL_PIDS=()
  stop_bg "${FIN_WATCH_PID}"
  stop_bg "${FIN_TD_PID}"
  FIN_WATCH_PID="" FIN_TD_PID=""
  for d in "${FIN_TD_DIRS[@]}"; do KUBE_CONTEXT="${CONTEXT}" "${FIN_TD_SCRIPT}" stop "${d}" >/dev/null 2>&1 || true; done
  if [[ "${FIN_REDIS_DOWN}" -eq 1 ]]; then
    echo "==> restoring ${FIN_REDIS_OPERATOR} to ${FIN_REDIS_REPLICAS} replicas" >&2
    k -n "${NEXUS_OPERATORS_NS}" scale deploy/"${FIN_REDIS_OPERATOR}" --replicas="${FIN_REDIS_REPLICAS}" >&2 || true
    FIN_REDIS_DOWN=0
  fi
  if [[ "${FIN_FLAG_PATCHED}" -eq 1 && -s "${FIN_ARGS_BACKUP}" ]]; then
    echo "==> restoring the ${OP_DEPLOY} arguments (${FIN_FLAG})" >&2
    k -n "${OP_NS}" patch deploy "${OP_DEPLOY}" --type=json \
      -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/$(manager_index)/args\",\"value\":$(cat "${FIN_ARGS_BACKUP}")}]" >&2 ||
      echo "==> restore failed; rerun hack/deploy-operator.sh tenant" >&2
    FIN_FLAG_PATCHED=0
  fi
  if [[ "${WEBHOOK_REMOVED}" -eq 1 && -s "${WEBHOOK_BACKUP}" ]]; then
    echo "==> restoring validatingwebhookconfiguration ${WH_CONFIG}" >&2
    k create -f "${WEBHOOK_BACKUP}" >&2 && WEBHOOK_REMOVED=0
  fi
  if [[ "${FIN_ORPHAN_LEFT}" -eq 1 ]]; then
    echo "==> deleting the orphaned extendednamespace ${FIN_QUE} (f7)" >&2
    k delete extendednamespace "${FIN_QUE}" --ignore-not-found --wait=false >&2 || true
    FIN_ORPHAN_LEFT=0
  fi
  [[ "${FINALIZER_RAN}" -eq 1 ]] || return 0
  for n in $(k get tenants -l "${FIN_LABEL}=true" -o json 2>/dev/null | jq -r --arg f "${FIN_KEEP}" '.items[]|select((.metadata.finalizers // [])|index($f))|.metadata.name'); do
    p="$(finalizer_remove_patch "$(k get tenant "${n}" -o json 2>/dev/null)" "${FIN_KEEP}")"
    [[ -n "${p}" ]] && k patch tenant "${n}" --type=json -p "${p}" >&2
  done
}

# ---------------------------------------------------------------------------------------------------
# Self-tests (run inside tenant-e2e.sh's self_test: its t helper and counters; never name a local n or fails)

fin_self_test() {
  local saved_steps="${FIN_STEPS}" o doc fx="${ROOT}/hack/e2e/selftest" d="${TMP}/st9" tj tl rs ev
  mkdir -p "${d}"
  t "fin_select_steps: f1,f4" pass fin_select_steps f1,f4
  t "fin_select_steps: f1,f4 selects ' f1 f4 '" pass test "${FIN_STEPS}" == " f1 f4 "
  t "fin_select_steps: a repeat is one" pass test "$(fin_select_steps f6,f6 && echo "${FIN_STEPS}")" == " f6 "
  t "fin_select_steps: f7 is selectable alone" pass test "$(fin_select_steps f7 && echo "${FIN_STEPS}")" == " f7 "
  t "fin_select_steps: f8 does not exist" fail fin_select_steps f8
  t "fin_select_steps: f0 is not selectable" fail fin_select_steps f0
  t "fin_select_steps: f9 is not selectable" fail fin_select_steps f2,f9
  t "fin_select_steps: nothing" fail fin_select_steps ""
  FIN_STEPS=" f3 "
  t "fin_step_on: a selected step" pass fin_step_on f3
  t "fin_step_on: a step left out" fail fin_step_on f4
  FIN_STEPS=""
  t "fin_step_on: every step when none was selected" pass fin_step_on f5
  FIN_STEPS="${saved_steps}"

  doc="$(BS_RUN_ID=st fin_tenant_doc "${FIN_CLAIM}" "${FIN_PAPA}" '{"redis":{"enabled":false}}' "[\"${FIN_KEEP}\"]")"
  t "fin_tenant_doc: our label, not the bootstrap one" pass jq -e --arg m "${BS_LABEL}" --arg h "${FIN_LABEL}" '.metadata.labels[$h]=="true" and (.metadata.labels|has($m)|not)' <<<"${doc}"
  t "fin_tenant_doc: the subdomain given, not the name" pass jq -e '.metadata.name=="papa-claim" and .spec.subdomain=="papa" and .spec.plan=="free"' <<<"${doc}"
  t "fin_tenant_doc: the dummy finalizer" pass jq -e --arg f "${FIN_KEEP}" '.metadata.finalizers==[$f]' <<<"${doc}"
  t "fin_tenant_doc: no finalizers unless asked" pass jq -e '.metadata|has("finalizers")|not' <<<"$(BS_RUN_ID=st fin_tenant_doc "${FIN_NOV}" "${FIN_NOV}" '{}')"
  t "fin_tenant_doc: an example.com admin with the fixture's name" pass jq -e '.spec.admin.firstName=="Leopold" and (.spec.admin.email|endswith("@example.com"))' <<<"${doc}"

  tj="$(jq -c . "${fx}/tenant-deleting.json")"
  local tl_list
  tl_list="$(jq -c '{items:[., (.metadata.name="b"|.metadata.finalizers=["x"]|del(.metadata.deletionTimestamp)), (.metadata.name="c"|.metadata.finalizers=["tlm.quantaspace.com/cleanup","tlm.quantaspace.com/cleanup"]|del(.metadata.deletionTimestamp)),
    (.metadata.name="d"|del(.metadata.deletionTimestamp))]}' <<<"${tj}")"
  t "JQ_FIN_NOT_ONCE: names the Tenant without it and the one with it twice" pass test "$(jq -r --arg f "${TLM_FINALIZER}" "${JQ_FIN_NOT_ONCE}" <<<"${tl_list}" | tr '\n' ' ')" == "b c "
  t "JQ_FIN_NOT_ONCE: a Tenant being deleted is not counted" pass test -z "$(jq -r --arg f "${TLM_FINALIZER}" "${JQ_FIN_NOT_ONCE}" <<<"{\"items\":[$(jq -c '.metadata.finalizers=[]' <<<"${tj}")]}")"
  t "fin_count: ours once" pass test "$(fin_count "${tj}" "${TLM_FINALIZER}")" == 1
  t "fin_count: the dummy once" pass test "$(fin_count "${tj}" "${FIN_KEEP}")" == 1
  local mflog="${d}/mf.log"
  : >"${mflog}"
  kubectl() { echo "$*" >>"${mflog}"; echo '{}'; }
  fin_get_mf tenant november >/dev/null
  fin_tl_line T tenant/november "${JQ_TL_TENANT}" tenant november >/dev/null
  fin_tl_sample november objects >/dev/null
  unset -f kubectl
  t "fin_get_mf: every managedFields read asks for them (--show-managed-fields)" pass test "$(grep -c . "${mflog}")" -ge 5 -a "$(grep -vc -- '--show-managed-fields' "${mflog}")" -eq 0
  t "mf_fin_time: the operator's main-resource entry that owns finalizers" pass test "$(mf_fin_time "${tj}")" == 2026-12-14T10:00:01Z
  t "mf_fin_time: nothing when only the e2e owns finalizers" pass test -z "$(mf_fin_time "$(jq -c '.metadata.managedFields|=map(select(.manager!="tlm-tenant-operator" or .subresource=="status"))' <<<"${tj}")")"

  printf '%s\n' '{"type":"ADDED","object":{"metadata":{"name":"n","finalizers":["e2e.tlm.quantaspace.com/keep"]}}}' \
    '{"type":"MODIFIED","object":{"metadata":{"name":"n","finalizers":["e2e.tlm.quantaspace.com/keep","tlm.quantaspace.com/cleanup"]}}}' \
    '{"type":"MODIFIED","object":{"metadata":{"name":"n","finalizers":["e2e.tlm.quantaspace.com/keep","tlm.quantaspace.com/cleanup"]},"status":{"phase":"Provisioning"}}}' >"${d}/w-good.json"
  printf '%s\n' '{"type":"ADDED","object":{"metadata":{"name":"n"}}}' '{"type":"MODIFIED","object":{"metadata":{"name":"n"},"status":{"phase":"Provisioning"}}}' \
    '{"type":"MODIFIED","object":{"metadata":{"name":"n","finalizers":["tlm.quantaspace.com/cleanup"]},"status":{"phase":"Provisioning"}}}' >"${d}/w-late.json"
  printf '%s\n' '{"type":"ADDED","object":{"metadata":{"name":"n","finalizers":["tlm.quantaspace.com/cleanup"]}}}' >"${d}/w-nostatus.json"
  t "watch_first_status_fin: the finalizer before the first status" pass watch_first_status_fin "${d}/w-good.json" "${TLM_FINALIZER}"
  t "watch_first_status_fin: status written before the finalizer" fail watch_first_status_fin "${d}/w-late.json" "${TLM_FINALIZER}"
  t "watch_first_status_fin: no version with a status" fail watch_first_status_fin "${d}/w-nostatus.json" "${TLM_FINALIZER}"

  o="$(finalizer_remove_patch "${tj}" "${FIN_KEEP}")"
  t "finalizer_remove_patch: tests and removes only that index" pass jq -e --arg f "${FIN_KEEP}" '.==[{op:"test",path:"/metadata/finalizers/0",value:$f},{op:"remove",path:"/metadata/finalizers/0"}]' <<<"${o}"
  t "finalizer_remove_patch: ours at index 1" pass jq -e '.[1].path=="/metadata/finalizers/1"' <<<"$(finalizer_remove_patch "${tj}" "${TLM_FINALIZER}")"
  t "finalizer_remove_patch: nothing for a finalizer not there" pass test -z "$(finalizer_remove_patch "${tj}" e2e.tlm.quantaspace.com/hold)"
  t "finalizer_remove_patch: nothing for an empty document" pass test -z "$(finalizer_remove_patch "" e2e.tlm.quantaspace.com/hold)"

  o="$(jq -r --arg ts 2026-12-14T10:00:05Z --arg f "${TLM_FINALIZER}" "${JQ_TL_TENANT}" <<<"${tj}")"
  t "JQ_TL_TENANT: the line's fields" pass test "${o% msg=*}" == "2026-12-14T10:00:05Z tenant/november phase=Deleting ready=False/Deleting ns=False/Deleting ing=- dt=2026-12-14T10:00:04Z ours=1 fin=e2e.tlm.quantaspace.com/keep,tlm.quantaspace.com/cleanup uid=U9"
  t "JQ_TL_TENANT: the message on one line, last" pass grep -qx '.* msg=deleting: waiting for ExtendedNamespace november' <<<"${o}"
  t "JQ_TL_TENANT: no spec value in the line" fail grep -qE 'example|Ottoline' <<<"${o}"
  o="$(jq -r --arg ts T "${JQ_TL_ENS}" <<<'{"metadata":{"name":"november","uid":"E1","creationTimestamp":"2026-12-14T10:00:02Z","deletionTimestamp":"2026-12-14T10:00:05Z","finalizers":["foregroundDeletion"],
    "managedFields":[{"manager":"tlm-tenant-operator","time":"2026-12-14T10:00:02Z"},{"manager":"tlm-extended-namespace-operator","time":"2026-12-14T10:00:09Z"}]},"status":{"conditions":[{"type":"Ready","status":"False","reason":"Terminating"}]}}')"
  t "JQ_TL_ENS: the line, with only the tenant operator's write time" pass test "${o}" == "T extendednamespace/november present ready=False/Terminating dt=2026-12-14T10:00:05Z fin=foregroundDeletion uid=E1 created=2026-12-14T10:00:02Z optime=2026-12-14T10:00:02Z"
  o="$(jq -r --arg ts T --arg ns tenant-november "${JQ_TL_OBJS}" <<<'{"items":[{"kind":"Secret","metadata":{"name":"auth-jwt","creationTimestamp":"C"},"data":{"JWT_SECRET":"c2VjcmV0"}}]}')"
  t "JQ_TL_OBJS: a Secret line has no data" pass test "${o}" == "T objects/tenant-november Secret/auth-jwt created=C optime=-"

  tl="${d}/tl"
  printf '%s\n' \
    '2026-12-14T10:00:03Z tenant/november phase=Ready ready=True/Ready ns=True/Ready ing=Ready dt=- ours=1 fin=k,c uid=U msg=ok' \
    '2026-12-14T10:00:03Z extendednamespace/november present ready=True/Ready dt=- fin=- uid=E1 created=2026-12-14T09:00:00Z optime=2026-12-14T09:00:00Z' \
    '2026-12-14T10:00:03Z namespace/tenant-november Active dt=-' \
    '2026-12-14T10:00:03Z objects/tenant-november AuthService/auth created=2026-12-14T09:00:01Z optime=2026-12-14T09:00:01Z' \
    '2026-12-14T10:00:05Z tenant/november phase=Deleting ready=False/Deleting ns=False/Deleting ing=Ready dt=2026-12-14T10:00:04Z ours=1 fin=k,c uid=U msg=deleting: x' \
    '2026-12-14T10:00:05Z extendednamespace/november present ready=False/Terminating dt=2026-12-14T10:00:05Z fin=foregroundDeletion uid=E1 created=2026-12-14T09:00:00Z optime=2026-12-14T09:00:00Z' \
    '2026-12-14T10:00:05Z namespace/tenant-november Terminating dt=2026-12-14T10:00:05Z' \
    '2026-12-14T10:00:05Z objects/tenant-november AuthService/auth created=2026-12-14T09:00:01Z optime=2026-12-14T09:00:01Z' \
    '2026-12-14T10:00:09Z tenant/november phase=Deleting ready=False/Deleting ns=False/Deleting ing=Ready dt=2026-12-14T10:00:04Z ours=1 fin=k,c uid=U msg=deleting: x' \
    '2026-12-14T10:00:09Z extendednamespace/november absent' \
    '2026-12-14T10:00:09Z namespace/tenant-november absent' \
    '2026-12-14T10:00:10Z tenant/november phase=Deleting ready=False/Deleting ns=False/Deleting ing=Ready dt=2026-12-14T10:00:04Z ours=0 fin=k uid=U msg=deleting: x' >"${tl}"
  t "tl_first_at: the first Deleting sample" pass test "$(tl_first_at "${tl}" tenant/november '^phase=Deleting ready=False/Deleting ')" == 2026-12-14T10:00:05Z
  t "tl_first_at: the ExtendedNamespace in the foreground" pass test "$(tl_first_at "${tl}" extendednamespace/november 'dt=[0-9][^ ]* fin=([^ ]*,)?foregroundDeletion(,|[ ])')" == 2026-12-14T10:00:05Z
  t "tl_first_at: our finalizer removed" pass test "$(tl_first_at "${tl}" tenant/november 'dt=[0-9][^ ]* ours=0 ')" == 2026-12-14T10:00:10Z
  t "tl_first_at: nothing when no line matches" pass test -z "$(tl_first_at "${tl}" tenant/november 'phase=Ready ready=False')"
  t "tl_gone_at: the namespace" pass test "$(tl_gone_at "${tl}" namespace/tenant-november)" == 2026-12-14T10:00:09Z
  t "tl_gone_at: an object never seen present is never gone" pass test -z "$(tl_gone_at <(printf '%s\n' 'T1 namespace/x absent' 'T2 namespace/x absent') namespace/x)"
  t "tl_gone_at: an error is not presence" pass test -z "$(tl_gone_at <(printf '%s\n' 'T1 namespace/x error' 'T2 namespace/x absent') namespace/x)"
  t "tl_uids: one ExtendedNamespace UID" pass test "$(tl_uids "${tl}" extendednamespace/november)" == E1
  t "tl_uids: a recreated ExtendedNamespace shows two" pass test "$(tl_uids <(cat "${tl}"; echo 'T extendednamespace/november present uid=E2') extendednamespace/november | wc -l)" -eq 2
  t "tl_writes_after: none after the deletionTimestamp" pass test -z "$(tl_writes_after "${tl}" november 2026-12-14T10:00:04Z)"
  t "tl_writes_after: an operator write after it" pass test -n "$(tl_writes_after <(cat "${tl}"; echo 'T objects/tenant-november HTTPRoute/auth created=2026-12-14T09:00:01Z optime=2026-12-14T10:00:06Z') november 2026-12-14T10:00:04Z)"
  t "tl_writes_after: a child created after it" pass test -n "$(tl_writes_after <(cat "${tl}"; echo 'T objects/tenant-november RedisInstance/redis created=2026-12-14T10:00:07Z optime=-') november 2026-12-14T10:00:04Z)"
  t "tl_writes_after: an ExtendedNamespace spec write after it" pass test -n "$(tl_writes_after <(cat "${tl}"; echo 'T extendednamespace/november present dt=x fin=- uid=E1 created=2026-12-14T09:00:00Z optime=2026-12-14T10:00:08Z') november 2026-12-14T10:00:04Z)"
  t "tl_writes_after: another tenant's objects do not count" pass test -z "$(tl_writes_after <(echo 'T objects/tenant-oscar X/y created=2026-12-14T11:00:00Z optime=-') november 2026-12-14T10:00:04Z)"
  t "tl_all_between: every Deleting sample in the window" pass tl_all_between "${tl}" tenant/november 2026-12-14T10:00:05Z 2026-12-14T10:00:11Z '^phase=Deleting '
  t "tl_all_between: a Ready sample in the window" fail tl_all_between "${tl}" tenant/november 2026-12-14T10:00:00Z 2026-12-14T10:00:11Z '^phase=Deleting '
  t "tl_all_between: no sample in the window" fail tl_all_between "${tl}" tenant/november 2026-12-14T11:00:00Z 2026-12-14T12:00:00Z '.'
  # A gate run's hand-over samples (finalizer 20): papa-claim took the host in the second papa went.
  printf '%s\n' "2026-12-22T05:37:36Z tenant/papa phase=Deleting ing=RouteAccepted dt=-" "2026-12-22T05:37:36Z tenant/papa-claim phase=Degraded ing=SubdomainConflict dt=-" \
    "2026-12-22T05:38:06Z tenant/papa phase=Deleting ing=RouteAccepted dt=-" "2026-12-22T05:38:06Z tenant/papa-claim phase=Degraded ing=SubdomainConflict dt=-" \
    "2026-12-22T05:38:07Z tenant/papa phase=Deleting ing=RouteAccepted dt=-" "2026-12-22T05:38:07Z tenant/papa-claim phase=Ready ing=RouteAccepted dt=-" \
    "2026-12-22T05:38:08Z tenant/papa absent" "2026-12-22T05:38:08Z tenant/papa-claim phase=Ready ing=RouteAccepted dt=-" >"${d}/tl20h"
  t "claim_waited: the claimant routed in the second its holder went" pass claim_waited "${d}/tl20h" 2026-12-22T05:37:35Z
  t "claim_waited: the claimant routed a second before that" fail claim_waited <(sed 's/05:38:06Z tenant\/papa-claim phase=Degraded ing=SubdomainConflict /05:38:06Z tenant\/papa-claim phase=Ready ing=RouteAccepted /' "${d}/tl20h") 2026-12-22T05:37:35Z
  t "claim_waited: a holder never gone" fail claim_waited <(grep -v absent "${d}/tl20h" | sed '$d') 2026-12-22T05:37:35Z
  t "tl_never: the ExtendedNamespace never deleted" pass tl_never <(grep -v 'extendednamespace/november' "${tl}"; echo 'T extendednamespace/november present ready=True/Ready dt=- fin=- uid=E1') extendednamespace/november '(^absent| dt=[0-9])'
  t "tl_never: a deletionTimestamp in one sample" fail tl_never "${tl}" extendednamespace/november ' dt=[0-9]'
  t "tl_never: an absent sample" fail tl_never <(echo 'T extendednamespace/x present dt=- uid=E'; echo 'T extendednamespace/x absent') extendednamespace/x '(^absent| dt=[0-9])'
  t "tl_never: a Terminating namespace" fail tl_never "${tl}" namespace/tenant-november '^(absent|Terminating)'
  t "tl_never: no sample of the object" fail tl_never "${tl}" namespace/tenant-quebec '^absent'
  local ens='{"metadata":{"name":"quebec","ownerReferences":[{"apiVersion":"tlm.quantaspace.com/v1alpha1","kind":"Tenant","name":"quebec","uid":"uid-quebec","controller":true}]}}'
  t "JQ_TENANT_OWNED: owned by its Tenant" pass jq -e "${JQ_TENANT_OWNED}" <<<"${ens}"
  t "JQ_TENANT_OWNED: an orphan" fail jq -e "${JQ_TENANT_OWNED}" <<<"$(jq -c '.metadata.ownerReferences=[]' <<<"${ens}")"
  t "JQ_ORPHAN_KEPT: no ownerReferences, not deleted" pass jq -e "${JQ_ORPHAN_KEPT}" <<<"$(jq -c 'del(.metadata.ownerReferences)' <<<"${ens}")"
  t "JQ_ORPHAN_KEPT: another kind of owner is fine" pass jq -e "${JQ_ORPHAN_KEPT}" <<<"$(jq -c '.metadata.ownerReferences[0].kind="ConfigMap"' <<<"${ens}")"
  t "JQ_ORPHAN_KEPT: still owned by the Tenant" fail jq -e "${JQ_ORPHAN_KEPT}" <<<"${ens}"
  t "JQ_ORPHAN_KEPT: orphaned but being deleted" fail jq -e "${JQ_ORPHAN_KEPT}" <<<"$(jq -c '.metadata.ownerReferences=[]|.metadata.deletionTimestamp="2026-12-14T10:00:00Z"' <<<"${ens}")"
  t "tl_changes: repeated states are dropped" pass test "$(tl_changes "${tl}" | grep -c 'objects/')" -eq 1
  t "tl_changes: every state change is kept" pass test "$(tl_changes "${tl}" | grep -c 'tenant/november')" -eq 3

  rs="${d}/routes"
  printf '%s\n' '100 tenant-papa auth papa.h' '100 --' '101 tenant-papa auth papa.h' '101 other x other.h' '101 --' '102 --' \
    '103 tenant-papa-claim auth papa.h' '103 --' >"${rs}"
  t "route_ns_max: one namespace per sample" pass test "$(route_ns_max "${rs}" papa.h)" == 1
  t "route_ns_max: two namespaces in one sample" pass test "$(route_ns_max <(printf '%s\n' '100 tenant-papa auth papa.h' '100 tenant-papa-claim auth papa.h' '100 --') papa.h)" == 2
  t "route_ns_max: two routes of one namespace are one" pass test "$(route_ns_max <(printf '%s\n' '100 tenant-papa auth papa.h' '100 tenant-papa ws papa.h' '100 --') papa.h)" == 1
  t "route_ns_max: a host in a list of hostnames" pass test "$(route_ns_max <(printf '%s\n' '100 a r x.h,papa.h' '100 b r papa.h' '100 --') papa.h)" == 2
  t "route_first: the claimant's first route" pass test "$(route_first "${rs}" papa.h tenant-papa-claim)" == 103
  t "route_first: a host name is matched whole" pass test -z "$(route_first <(echo '100 tenant-papa-claim auth xpapa.h') papa.h tenant-papa-claim)"

  ev='{"items":[{"involvedObject":{"kind":"Tenant","name":"oscar","uid":"U1"},"reason":"DeletionStarted","type":"Normal","count":1,"message":"m"},
    {"involvedObject":{"kind":"Tenant","name":"oscar","uid":"U1"},"reason":"DeletionBlocked","type":"Warning","series":{"count":2},"message":"m"},
    {"involvedObject":{"kind":"Tenant","name":"oscar","uid":"U0"},"reason":"DeletionStarted","type":"Normal","count":1,"message":"an earlier run"},
    {"involvedObject":{"kind":"ExtendedNamespace","name":"oscar","uid":"U1"},"reason":"DeletionStarted","type":"Normal","count":1,"message":"m"}]}'
  o="$(jq -c --arg t oscar --arg u U1 "${JQ_FIN_EVENTS}" <<<"${ev}")"
  t "JQ_FIN_EVENTS: only this Tenant's UID" pass test "$(ev_count "${o}" DeletionStarted)" == 1
  t "ev_count: series.count counts as the count (a repeated Warning)" pass test "$(ev_count "${o}" DeletionBlocked Warning)" == 2
  t "ev_count: the type must match" pass test "$(ev_count "${o}" DeletionBlocked Normal)" == 0
  t "ev_count: no such event" pass test "$(ev_count "${o}" DeletionCompleted)" == 0

  t "les_are_buckets: Prometheus 3 spellings" pass les_are_buckets 5.0 10.0 30.0 60.0 120.0 300.0 600.0 1800.0 3600.0 +Inf
  t "les_are_buckets: client spellings, any order" pass les_are_buckets +Inf 3600 5 10 30 60 120 300 600 1800
  t "les_are_buckets: a missing bucket" fail les_are_buckets 5 10 30 60 120 300 600 1800 +Inf
  t "les_are_buckets: the default buckets" fail les_are_buckets 0.005 0.01 0.025 0.05 0.1 0.25 0.5 1 2.5 5 10 +Inf

  printf '%s\n' 'earlier part' 'PASS [teardown] chart render' "${FIN_TD_MARKER} for tenant-x, T" 'PASS [teardown] A/a: cleared' 'PASS [teardown] B/b: cleared' 'FAIL [teardown] C/c: not cleared' >"${d}/td"
  t "td_verdicts: counts after the last marker only" pass test "$(td_verdicts "${d}/td" "${FIN_TD_MARKER}")" == "2 1"
  t "td_verdicts: a missing file is 0 0" pass test "$(td_verdicts "${d}/none" "${FIN_TD_MARKER}")" == "0 0"

  # The collector on realtime-gateway's real teardown lines (fixture): its refusals run to 204 characters, and the
  # excerpt must keep the "being terminated" at their end for them to count as terminating, not other.
  local tdx="${fx}/teardown-realtime-gateway.jsonl" td13="${d}/td13"
  fin_td13() { # <excerpt lines> [kind name gone-ts]: a one-object finalizer 13 section, as finish writes it
    local kind="${2:-RealtimeGateway}" name="${3:-realtime-gateway}" gone="${4:-2026-12-15T23:16:34Z}"
    printf '%s\n' "== teardown of tenant-november, from 2026-12-15T23:16:20Z" "-- objects with finalizers at start (kind, name, finalizers)"
    printf '%s\t%s\t%s\n' "${kind}" "${name}" "${FIN_HELM_FINALIZER}"
    printf '%s\n' "-- timeline (1 s samples)" "${gone} ${kind}/${name} finalizers cleared (object gone)" \
      "-- operator log excerpts for tenant-november (ts | level | msg | kind/name | error)" "# nexus-${name}-operator: $(wc -l <<<"$1") lines" "$1" "-- verdicts"
  }
  o="$("${FIN_TD_SCRIPT}" excerpt "${tdx}" tenant-november)"
  t "collector excerpt: a 204-character refusal keeps its \"being terminated\"" pass test "$(grep -c 'because it is being terminated$' <<<"${o}")" -eq 2
  fin_td13 "${o}" >"${td13}"
  rs="$("${FIN_TD_SCRIPT}" reclassify "${td13}" 2>&1)"
  t "collector verdict: realtime-gateway's refusals and the conflict after them are terminating" pass grep -qF "PASS [teardown] RealtimeGateway/realtime-gateway: ${FIN_HELM_FINALIZER} cleared at 2026-12-15T23:16:34Z; 3 terminating (max 24), 0 other" <<<"${rs}"
  fin_td13 "$(jq -Rr 'fromjson|[.ts, .level, .msg, ((.kind // "") + "/" + .name), ((.error // "")|.[0:200])]|join(" | ")' "${tdx}")" >"${td13}"
  t "collector verdict: cut at 200 characters (the 19r2 bug), the same lines are 3 other" pass grep -qF "3 other (max 1)" <("${FIN_TD_SCRIPT}" reclassify "${td13}" 2>&1)
  fin_td13 "2026-12-15T23:16:30Z | error | Release failed | RealtimeGateway/realtime-gateway | failed to install release: chart not found
2026-12-15T23:16:31Z | error | Release failed | RealtimeGateway/realtime-gateway | failed to install release: timed out
${o}" >"${td13}"
  t "collector verdict: two unrelated errors still fail the object" pass grep -qF "FAIL [teardown] RealtimeGateway/realtime-gateway: too many other errors" <("${FIN_TD_SCRIPT}" reclassify "${td13}" 2>&1)
  # A gate run's redis teardown (fixture): Helm's purge found the release Secret the namespace sweep had deleted,
  # logged twice in one second, then "Release not found" and the finalizer removed.
  fin_td13 "$(cat "${fx}/teardown-redis-purge.txt")" RedisInstance redis 2026-12-22T04:53:32Z >"${td13}"
  t "collector verdict: a purge of a release the sweep deleted is terminating, not other" pass grep -qF "PASS [teardown] RedisInstance/redis: ${FIN_HELM_FINALIZER} cleared at 2026-12-22T04:53:32Z; 2 terminating (max 24), 0 other" <("${FIN_TD_SCRIPT}" reclassify "${td13}" 2>&1)
  # Another run's video-calls teardown (fixture): the Secret went between Helm's read and its delete, so the API
  # server's NotFound comes back instead of the driver's "release: not found".
  fin_td13 "$(cat "${fx}/teardown-video-purge.txt")" VideoService video-calls 2026-12-22T05:48:34Z >"${td13}"
  t "collector verdict: a purge whose Secret went mid-delete is terminating, not other" pass grep -qF "PASS [teardown] VideoService/video-calls: ${FIN_HELM_FINALIZER} cleared at 2026-12-22T05:48:34Z; 2 terminating (max 24), 0 other" <("${FIN_TD_SCRIPT}" reclassify "${td13}" 2>&1)
  # The same run's messaging teardown in search 19 (fixture): 6 refused reconciles, 13 lines, in 05:08:20 to 05:08:21.
  local bo; bo="$(cat "${fx}/teardown-messaging-backoff.txt")"
  fin_td13 "${bo}" MessagingService messaging 2026-12-22T05:08:22Z >"${td13}"
  t "collector verdict: 13 refusal lines in 2s are within the backoff bound (N = 9, max 27)" pass grep -qF "PASS [teardown] MessagingService/messaging: ${FIN_HELM_FINALIZER} cleared at 2026-12-22T05:08:22Z; 13 terminating (max 27), 0 other" <("${FIN_TD_SCRIPT}" reclassify "${td13}" 2>&1)
  fin_td13 "$(grep -m1 '| Release failed |' <<<"${bo}" | sed 's/05:08:20Z/05:08:21Z/' | awk '{ for (i = 0; i < 28; i++) print }'; grep 'Removing finalizer' <<<"${bo}")" MessagingService messaging 2026-12-22T05:08:22Z >"${td13}"
  t "collector verdict: 28 refusals in one second outrun the backoff (max 24)" pass grep -qF "FAIL [teardown] MessagingService/messaging: too many terminating-namespace errors; 28 terminating (max 24)" <("${FIN_TD_SCRIPT}" reclassify "${td13}" 2>&1)
  fin_td13 "${bo}
2026-12-22T05:08:22Z | error | Release failed | MessagingService/messaging | $(grep -m1 '| Release failed |' <<<"${bo}" | awk -F' [|] ' '{ print $5 }')" MessagingService messaging 2026-12-22T05:08:22Z >"${td13}"
  t "collector verdict: a refusal after the finalizer cleared still fails" pass grep -qF "FAIL [teardown] MessagingService/messaging: errors after its finalizer cleared" <("${FIN_TD_SCRIPT}" reclassify "${td13}" 2>&1)
  unset -f fin_td13

  printf '%s\n' "2026-12-15T23:18:34Z tenant/oscar phase=Deleting ready=False/Deleting x" "2026-12-15T23:18:37Z tenant/oscar phase=Deleting ready=False/DeletionBlocked x" >"${d}/tl16"
  t "fin_tl_has: the timeline holds the DeletionBlocked sample" pass fin_tl_has "${d}/tl16" tenant/oscar "ready=False/DeletionBlocked "
  t "fin_tl_has: not for another Tenant" fail fin_tl_has "${d}/tl16" tenant/papa "ready=False/DeletionBlocked "
  printf '%s\n' "2026-12-15T23:42:33Z namespace/tenant-papa Terminating dt=x" "2026-12-15T23:42:34Z namespace/tenant-papa error" "2026-12-15T23:42:35Z namespace/tenant-papa absent" >"${d}/tl20"
  t "tl_last_seen: the last present sample, an error sample skipped" pass test "$(tl_last_seen "${d}/tl20" namespace/tenant-papa)" == 2026-12-15T23:42:33Z
  t "tl_last_seen: nothing for an object never gone" pass test -z "$(tl_last_seen "${d}/tl16" tenant/oscar)"
  t "tl_first_at: the first DeletionBlocked sample" pass test "$(tl_first_at "${d}/tl16" tenant/oscar "ready=False/DeletionBlocked ")" == 2026-12-15T23:18:37Z

  t "dashboard: valid JSON with uid tlm-deletion" pass jq -e '.uid=="tlm-deletion" and (.panels|length>=3)' "${FIN_DASHBOARD}"
  t "dashboard: a query on the deleting gauge by state" pass grep -q "${FIN_M_DELETING}" <(dash_exprs "${FIN_DASHBOARD}")
  t "dashboard: p50 and p95 of the duration histogram" pass test "$(dash_exprs "${FIN_DASHBOARD}" | grep -cE "histogram_quantile\\(0\\.(50|95), .*${FIN_M_DURATION}_bucket")" -eq 2
  t "dashboard: completed deletions per hour" pass grep -qF "increase(${FIN_M_DURATION}_count[1h])" <(dash_exprs "${FIN_DASHBOARD}")
  t "dashboard: no Grafana-only variable in a query f6 runs as PromQL" fail grep -q '\$__' <(dash_exprs "${FIN_DASHBOARD}")
  t "dashboard: listed in the kustomization" pass grep -qx '      - tlm-deletion.json' "$(dirname "${FIN_DASHBOARD}")/kustomization.yaml"

  # fin_cleanup after an aborted run: samplers, the watch and the collector's finish are gone, the collector is told
  # to stop its followers, and the Redis operator, the flag, the webhook and the dummy finalizer are put back.
  # kubectl and the collector are stubs that log what they were asked.
  local klog="${d}/k.log" saved=("${FIN_TD_SCRIPT}" "${FIN_ARGS_BACKUP}" "${FIN_TD_DIRS[@]}") pids pp alive=0
  : >"${klog}"
  printf '#!/usr/bin/env bash\necho "collector $*" >>%q\n' "${klog}" >"${d}/collector"
  chmod +x "${d}/collector"
  kubectl() { echo "$*" >>"${klog}"; [[ "$*" == *"get tenants"* ]] && jq -c . "${fx}/tenant-deleting.json" | jq -c '{items:[.]}'; [[ "$*" == *"get tenant november"* ]] && jq -c . "${fx}/tenant-deleting.json"; return 0; }
  sleep 30 & FIN_TL_PIDS[${d}/tl-a]=$!
  sleep 30 & FIN_WATCH_PID=$!
  sleep 30 & FIN_TD_PID=$!
  pids="${FIN_TL_PIDS[${d}/tl-a]} ${FIN_WATCH_PID} ${FIN_TD_PID}"
  touch "${d}/tl-a.on"
  echo '["--a=1"]' >"${d}/args.json"
  FIN_TD_SCRIPT="${d}/collector" FIN_ARGS_BACKUP="${d}/args.json" FIN_TD_DIRS=("${d}/w1")
  FIN_REDIS_DOWN=1 FIN_REDIS_REPLICAS=1 FIN_FLAG_PATCHED=1 FINALIZER_RAN=1 WEBHOOK_REMOVED=0 FIN_ORPHAN_LEFT=1
  fin_cleanup 2>/dev/null
  unset -f kubectl
  for pp in ${pids}; do kill -0 "${pp}" 2>/dev/null && alive=1; done
  t "fin_cleanup: the samplers, the watch and the collector's finish are gone" pass test "${alive}" -eq 0
  t "fin_cleanup: a sampler's on-file is removed" fail test -e "${d}/tl-a.on"
  t "fin_cleanup: the collector is told to stop its followers" pass grep -qx "collector stop ${d}/w1" "${klog}"
  t "fin_cleanup: the Redis operator is scaled back" pass grep -q "scale deploy/${FIN_REDIS_OPERATOR} --replicas=1" "${klog}"
  t "fin_cleanup: the operator's arguments are put back" pass grep -qF '"value":["--a=1"]' "${klog}"
  t "fin_cleanup: only the dummy finalizer is removed" pass grep -qF "patch tenant november --type=json -p [{\"op\":\"test\",\"path\":\"/metadata/finalizers/0\",\"value\":\"${FIN_KEEP}\"}" "${klog}"
  t "fin_cleanup: f7's orphaned ExtendedNamespace is deleted" pass grep -q "delete extendednamespace ${FIN_QUE} --ignore-not-found --wait=false" "${klog}"
  t "fin_cleanup: state reset" pass test "${FIN_REDIS_DOWN}${FIN_FLAG_PATCHED}${FIN_ORPHAN_LEFT}${FIN_WATCH_PID}${FIN_TD_PID}${#FIN_TL_PIDS[@]}" == 0000
  : >"${klog}"
  kubectl() { echo "$*" >>"${klog}"; return 0; }
  FIN_TD_DIRS=() FINALIZER_RAN=0
  fin_cleanup 2>/dev/null
  unset -f kubectl
  t "fin_cleanup with nothing to undo touches nothing" fail grep -q . "${klog}"
  FIN_TD_SCRIPT="${saved[0]}" FIN_ARGS_BACKUP="${saved[1]}" FIN_TD_DIRS=("${saved[@]:2}")
}
