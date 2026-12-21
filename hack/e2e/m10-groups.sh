# shellcheck shell=bash
# Copyright 2026 The TLM Authors
# SPDX-License-Identifier: Apache-2.0
#
# Milestone 10 group of hack/tenant-e2e.sh: "search" (section 4 of .verification/m10-demo-and-docs/00-brief.md,
# AC 3 and 10 to 22, and Addendum A.5: the real Nexus app, AC 32 to 38 and 43, in step s7). tenant-e2e.sh sources this file after m09-groups.sh and uses the helpers of every file before
# it (m8_tenant_doc, m8_redact, m8_remember, leak_scan, doc, deny_create, expect_allowed, prom_rec, scrape_now,
# fin_td_start, fin_td_finish, td_verdicts, fin_tl_stop, tl_first_at, tl_never, tl_changes, ...), so nothing here
# runs on its own.
#
#   search              every step: s0 (setup), s1 to s7, s9 (teardown), in the order s0 s1 s2 s3 s7 s6 s4 s5 s9
#   search:<step,...>   only those of s1 to s7; s0 and s9 always run (m10_select_steps)
#
# Nexus's seventh service, search, is onboarded with no TLM change: its blueprint (nexus/blueprints/extra/search.yaml)
# is not in the default catalog, so we register it here and remove it again. Each selected step sets up what it
# needs, so it also runs alone: s3 to s7 register the blueprint themselves when s2 did not, s6 sends its own
# search requests, and s7 creates tango when s3 did not. The group uses its own label (SR_LABEL) and its own
# Tenants (romeo, sierra, tango), with run-generated admins at example.com registered in M8_VALUES. romeo has
# video-calls with maxParticipants 2 (s7's room-full check).
#
# s7 signs each admin in (the setup link from Mailpit, a run-generated password, POST /login) and uses the app with
# the JWT. Setup tokens, passwords and JWTs live only in mode 0600 files in the private TMP and are registered in
# M8_VALUES, with our message texts and search word. Recorded commands name those files (-H @<file>, --json
# @<file>), and we record status codes, the X-Nexus-Service header, ids and the answers' keys, never a message
# text, a token or the search word. 79-app-hygiene.txt scans the service logs, Tempo spans and the evidence for
# all of them (AC 43).
#
# Hygiene, on top of m08-groups.sh's: every admin value is registered in M8_VALUES and every status line goes
# through m8_redact. The timeline records names, times, phases and condition statuses, never a spec or a Secret.
# resourceVersion snapshots read Secrets by name and resourceVersion only (jsonpath), never their data. The search
# blueprint is deleted, and every SearchService waited out, by m10_cleanup from the EXIT trap.

# ---------------------------------------------------------------------------------------------------
# The contract we test against (the PE's names, brief section 2). Each can be overridden from the environment.

SR_BP="${E2E_SR_BLUEPRINT:-search}"                                           # the blueprint, Service, route and cert name
SR_FILE="${E2E_SR_FILE:-${NEXUS_DIR}/blueprints/extra/search.yaml}"           # recorded as ${SR_FILE}
SR_KIND="${E2E_SR_KIND:-SearchService}"
SR_RESOURCE="${E2E_SR_RESOURCE:-searchservices.nexus.quantaspace.com}"        # also the CRD name
SR_COND="${E2E_SR_COND:-SearchServiceReady}"
SR_DEP_COND="${E2E_SR_DEP_COND:-MessagingServiceReady}"                       # dependsOn: [auth, messaging] (A.2)
SR_OPERATOR="${E2E_SR_OPERATOR:-nexus-search-operator}"                       # in NEXUS_OPERATORS_NS
SR_POD_SELECTOR="${E2E_SR_POD_SELECTOR:-app.kubernetes.io/name=search}"
SR_PATH=/search
SR_RULE="${SR_BP}: Exact ${SR_PATH} -> ${SR_BP}:8443"                          # route_rules_table's line for the one rule
SR_WAIT="${E2E_SR_WAIT_SECONDS:-300}"                                         # AC 14, 18, 19, 20
SR_DASHBOARD="${NEXUS_DIR}/deploy/dashboards/nexus-services.json"
SR_DASHBOARD_CM=nexus-services-dashboard                                      # in OBS_NS, when nexus make dashboards ran
SR_NEXUS_RBAC="${NEXUS_DIR}/deploy/tlm/tenant-operator-rbac.yaml"
SR_NEXUS_ROLE=tlm-tenant-operator-nexus                                       # the ClusterRole that file ships
SR_TLM_ROLE=tlm-tenant-operator                                               # TLM's own ClusterRole
SR_BASE="${E2E_M10_BASE:-3f96228}"                                            # the M9 tip (AC 3)
SR_ENS_SELECTOR=app.kubernetes.io/name=tlm-extended-namespace-operator
SR_HELM_FINALIZER=helm.sdk.operatorframework.io/uninstall-release

SR_LABEL=e2e.tlm.quantaspace.com/m10
SR_ROMEO=romeo SR_SIERRA=sierra SR_TANGO=tango
SR_ROMEO_FEATURES='{"video-calls":{"enabled":true,"parameters":{"maxParticipants":2}}}'   # A.5: s7's room-full check
SR_TENANTS=("${SR_ROMEO}" "${SR_SIERRA}" "${SR_TANGO}")
M8_FIRST[${SR_ROMEO}]=Isolde M8_LAST[${SR_ROMEO}]=Brackenbury
M8_FIRST[${SR_SIERRA}]=Caspian M8_LAST[${SR_SIERRA}]=Wetherell
M8_FIRST[${SR_TANGO}]=Philomena M8_LAST[${SR_TANGO}]=Ashcombe
PII_NAMES="${PII_NAMES}|Isolde|Brackenbury|Caspian|Wetherell|Philomena|Ashcombe"

SEARCH_RAN=0
SR_STEPS=""          # empty: every step; else " s1 s3 " from m10_select_steps
SR_OPS0=""           # s0: the tenant and ExtendedNamespace operator pods (name, uid, restarts)
SR_SNAP0=""          # s0: romeo's child CRs, routes, policies and Secrets with their resourceVersions
SR_ROUTES0=""        # s1: "<method> <path> <answer>" of every ROUTE_CASES case on romeo before registration
SR_HITS=0            # s2 or s6 sent search requests to romeo
SR_ROMEO_DELETED=0
SR_EV_FILES=()       # our evidence files, for s9's leak scan
SR_TL_FILES=()       # our timeline files (their samplers are in FIN_TL_PIDS)

# ---------------------------------------------------------------------------------------------------
# Pure helpers (covered by --self-test)

# m10_select_steps <step,...>: the requested steps of s1 to s7. Fails on anything else.
m10_select_steps() {
  local want=() s sel=" "
  IFS=', ' read -r -a want <<<"$1"
  [[ ${#want[@]} -gt 0 ]] || { echo "search: name at least one step (s1 to s7)" >&2; return 1; }
  for s in "${want[@]}"; do
    [[ " s1 s2 s3 s4 s5 s6 s7 " == *" ${s} "* ]] || { echo "search: no step ${s}; steps: s1 s2 s3 s4 s5 s6 s7 (s0 and s9 always run)" >&2; return 1; }
    [[ "${sel}" == *" ${s} "* ]] || sel+="${s} "
  done
  SR_STEPS="${sel}"
}
sr_step_on() { [[ -z "${SR_STEPS}" || "${SR_STEPS}" == *" $1 "* ]]; }

# sr_tenant_doc <name> <plan> <features JSON>: the M8 Tenant document with SR_LABEL in place of M8_LABEL.
sr_tenant_doc() {
  m8_tenant_doc "$1" "$2" "$3" | jq -c --arg m "${M8_LABEL}" --arg h "${SR_LABEL}" '.metadata.labels |= (del(.[$m]) + {($h):"true"})'
}

# The Tenants a blueprint applies to, from a Tenant list: not being deleted, plan in $plans, the blueprint and each
# of $deps not disabled. A missing feature is enabled (optOut). jq's // treats false as missing, so we compare.
JQ_SR_ELIGIBLE='.items[]|select(.metadata.deletionTimestamp==null)|select((.spec.plan // "free") as $p|any($plans[]; . == $p))
  |select(.spec.features[$bp].enabled != false and ([$deps[] as $d|.spec.features[$d].enabled != false]|all))|.metadata.name'

# ac3_path_ok <path>: a path AC 3 allows the milestone to change (brief section 9, AC 3).
ac3_path_ok() {
  case "$1" in
    operators/*_test.go | operators/*/testdata/*) return 0 ;;
    hack/e2e/* | hack/tenant-e2e.sh | hack/walkthrough.sh | hack/record-walkthrough.sh | hack/coverage-floor*) return 0 ;;
    Makefile | README.md | docs/*) return 0 ;;
    # Approved amendments: CLAUDE.md follows the docs, and the local kind node allows 250 pods (ADR decision 75).
    CLAUDE.md | deploy/kind/cluster.yaml) return 0 ;;
  esac
  return 1
}

# sr_changed <before> <after> [exclude ERE]: the "<kind>/<name> rv=<rv>" lines of before that after does not hold
# unchanged (an object changed or went), less those matching the ERE. New objects in after are not listed.
sr_changed() {
  LC_ALL=C comm -23 <(printf '%s\n' "$1" | grep . | LC_ALL=C sort -u) <(printf '%s\n' "$2" | grep . | LC_ALL=C sort -u) |
    if [[ -n "${3:-}" ]]; then grep -vE -- "$3"; else cat; fi
}
# The snapshot lines of the search objects themselves: its child CR, route, policy, Certificate Secret and Helm release.
sr_own_re() { printf '^[^/]+/(%s|%s-tls|sh\\.helm\\.release\\.v1\\.%s\\.v[0-9]+) ' "${SR_BP}" "${SR_BP}" "${SR_BP}"; }

# sr_rule_lines <route_rules_table output>: the rules of the search route.
sr_rule_lines() { grep -E "^${SR_BP}: " <<<"$1"; }

# sr_after <earlier ISO time> <later ISO time>: both set and the second not before the first (1s resolution).
sr_not_before() { [[ -n "$1" && -n "$2" && ! "$2" < "$1" ]]; }

# quota_report < ResourceQuota list JSON: "<quota> <key> used <u> of <hard> headroom <h> ok|OVER" per hard key.
# Exits non-zero when any used exceeds its hard, or when there is no quota.
QUOTA_PY='import json, re, sys
UNITS = {"": 1, "m": 1e-3, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40}
def q(s):
    m = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)([A-Za-z]*)", str(s))
    return float(m.group(1)) * UNITS[m.group(2)]
def show(v, unit):
    return ("%gm" % (v * 1000)) if unit == "cpu" else ("%gMi" % (v / 2**20)) if unit == "mem" else ("%g" % v)
items, bad = json.load(sys.stdin).get("items", []), 0
for rq in items:
    st = rq.get("status", {})
    hard, used = st.get("hard", {}), st.get("used", {})
    for k in sorted(hard):
        u, h = q(used.get(k, "0")), q(hard[k])
        unit = "cpu" if k.endswith("cpu") else "mem" if ("memory" in k or "storage" in k) else ""
        ok = u <= h
        bad |= not ok
        print(rq["metadata"]["name"], k, "used", used.get(k, "0"), "of", hard[k], "headroom", show(h - u, unit), "ok" if ok else "OVER")
sys.exit(1 if bad or not items else 0)'
quota_report() { python3 -I -c "${QUOTA_PY}"; }

# sr_dash_query <dashboard JSON file> <tenant>: the dashboard's request-rate query ("sum by (service) (rate(
# http_requests_total{...}[...]))", without a code matcher) with its variables filled in as Grafana would for that
# tenant and every service.
sr_dash_query() {
  jq -r --arg t "$2" '[..|objects|.expr? // empty|select(startswith("sum by (service) (rate(http_requests_total{") and (contains("code")|not))][0] // empty
    | gsub("\\$tenant"; $t) | gsub("\\$service"; ".*") | gsub("\\$__rate_interval"; "5m")' "$1"
}

# td_object_verdict <evidence file> <marker> <Kind/name>: PASS or FAIL from the collector's [AC 13] line for that
# object after the last marker line, or "none".
td_object_verdict() {
  awk -v m="$2" -v o="$3" 'index($0, m) == 1 { v = "none"; next }
    /^(PASS|FAIL) \[AC 13\] / { if (index($0, $1 " [AC 13] " o ": ") == 1) v = $1 } END { print (v == "" ? "none" : v) }' "$1" 2>/dev/null || echo none
}

# The timeline line: "<ISO time> tenant/<t> phase=<p> ready=<TenantReady> dep=<SR_DEP_COND> sr=<SR_COND status/reason>"
# (sr_tl_sample appends ens, cert, cr, route and btp). Conditions and phase only, no spec.
JQ_SR_TL='def c($t): ([.status.conditions[]?|select(.type==$t)][0] // {});
  "\($ts) tenant/\(.metadata.name) phase=\(.status.phase // "-") ready=\(c("TenantReady").status // "-") dep=\(c($dep).status // "-") sr=\(c($sr).status // "-")/\(c($sr).reason // "-")"'

# ---------------------------------------------------------------------------------------------------
# Cluster helpers

sr_ev_open() { ev_open "$1" "$2"; SR_EV_FILES+=("$1"); }

sr_create() { # <AC> <name> <plan> <features JSON>
  M8_DOC[$2]="$(sr_tenant_doc "$2" "$3" "$4")"
  doc "$2.json" "${M8_DOC[$2]}"
  expect_allowed "$1" "create Tenant $2 (plan $3, features $4)" "k apply --server-side --field-manager=tlm-e2e -f \$M/$2.json"
}

sr_registered() { k get serviceblueprint "${SR_BP}" >/dev/null 2>&1; }
# sr_none_anywhere: the API answers, and no SearchService exists in any namespace.
sr_none_anywhere() { local o; o="$(k get "${SR_RESOURCE}" -A -o name 2>/dev/null)" || return 1; [[ -z "${o}" ]]; }
sr_cr_exists() { k -n "tenant-$1" get "${SR_RESOURCE}" "${SR_BP}" >/dev/null 2>&1; }
sr_route_exists() { k -n "tenant-$1" get httproutes.gateway.networking.k8s.io "${SR_BP}" >/dev/null 2>&1; }
sr_ens_has() { k get extendednamespace "$1" -o json 2>/dev/null | jq -e --arg b "${SR_BP}" '(.spec.services // [])|index($b) != null' >/dev/null; }

# sr_has_search <tenant>: search fully onboarded: the child, SR_COND True, the route and its policy, TenantReady.
sr_has_search() {
  sr_cr_exists "$1" && [[ "$(cond "$1" "${SR_COND}" status 2>/dev/null)" == True ]] && sr_route_exists "$1" &&
    btp_exists "$1" "${SR_BP}" && sr_ens_has "$1" && tenant_ready "$1"
}

# sr_ns_leftovers <tenant>: "<kind>/<name>" of every search object still in tenant-<t> (and its ExtendedNamespace entry).
sr_ns_leftovers() {
  local ns="tenant-$1" r
  for r in "${SR_RESOURCE}" httproutes.gateway.networking.k8s.io backendtlspolicies.gateway.networking.k8s.io serviceaccounts \
    roles.rbac.authorization.k8s.io rolebindings.rbac.authorization.k8s.io certificates.cert-manager.io; do
    k -n "${ns}" get "${r}" "${SR_BP}" >/dev/null 2>&1 && echo "${r%%.*}/${SR_BP}"
  done
  sr_ens_has "$1" && echo "extendednamespace/$1:spec.services[${SR_BP}]"
  return 0
}
sr_no_search() { [[ -z "$(sr_ns_leftovers "$1")" ]] && tenant_ready "$1"; }

# sr_snapshot <tenant>: "<resource>/<name> rv=<rv>" of every child CR, HTTPRoute, BackendTLSPolicy and Secret in
# tenant-<t>, sorted. Secrets are read by jsonpath: names and resourceVersions only.
sr_snapshot() {
  local r
  for r in $(printf '%s\n' "${BP_RESOURCE[@]}" | sort -u) httproutes.gateway.networking.k8s.io backendtlspolicies.gateway.networking.k8s.io secrets; do
    k -n "tenant-$1" get "${r}" -o 'jsonpath={range .items[*]}{.metadata.name} {.metadata.resourceVersion}{"\n"}{end}' 2>/dev/null |
      awk -v r="${r%%.*}" 'NF == 2 { print r "/" $1 " rv=" $2 }'
  done | LC_ALL=C sort
}

# sr_op_pods: "<name> uid=<uid> restarts=<n>" of the tenant and ExtendedNamespace operator pods (AC 17).
sr_op_pods() {
  local sel
  for sel in "${OP_SELECTOR}" "${SR_ENS_SELECTOR}"; do
    k -n "${OP_NS}" get pods -l "${sel}" -o json |
      jq -r '.items[]|select(.metadata.deletionTimestamp==null)|"\(.metadata.name) uid=\(.metadata.uid) restarts=\([.status.containerStatuses[]?.restartCount]|add // 0)"'
  done | sort
}

sr_eligible() { # [tenant to leave out]: the Tenants the registered blueprint applies to
  local bp
  bp="$(k get serviceblueprint "${SR_BP}" -o json 2>/dev/null)" || return 1
  k get tenants -o json | jq -r --argjson plans "$(jq -c '.spec.eligibility.plans // []' <<<"${bp}")" \
    --argjson deps "$(jq -c '.spec.dependsOn // []' <<<"${bp}")" --arg bp "${SR_BP}" "${JQ_SR_ELIGIBLE}" | grep -vx -- "${1:-}"
}

sr_left() { local l=$((SR_WAIT - ($(date -u +%s) - $1))); ((l > 0)) || l=1; echo "${l}"; }   # <start epoch>: seconds left

# The timeline sampler: every second, one sr_tl_sample line of the tenant. Its PID goes in FIN_TL_PIDS, so
# fin_tl_stop ends it and m09_cleanup stops it on any exit.
sr_tl_sample() { # <tenant>
  local t="$1" ns="tenant-$1" ts tj ens=no cert cr route=no btp=no
  ts="$(date -u +%FT%TZ)"
  tj="$(k get tenant "${t}" -o json 2>/dev/null)" || { echo "${ts} tenant/${t} error"; return 0; }
  sr_ens_has "${t}" && ens=yes
  cert="$(k -n "${ns}" get certificates.cert-manager.io "${SR_BP}" -o json 2>/dev/null | jq -r '[.status.conditions[]?|select(.type=="Ready")][0].status // "-"')"
  cr="$(k -n "${ns}" get "${SR_RESOURCE}" "${SR_BP}" -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)"
  sr_route_exists "${t}" && route=yes
  btp_exists "${t}" "${SR_BP}" && btp=yes
  printf '%s ens=%s cert=%s cr=%s route=%s btp=%s\n' "$(jq -r --arg ts "${ts}" --arg dep "${SR_DEP_COND}" --arg sr "${SR_COND}" "${JQ_SR_TL}" <<<"${tj}")" \
    "${ens}" "${cert:-absent}" "${cr:-absent}" "${route}" "${btp}"
}
sr_tl_start() { # <file> <tenant>
  local f="$1" t="$2"
  : >"${f}"
  touch "${f}.on"
  (
    while [[ -e "${f}.on" ]]; do
      sr_tl_sample "${t}"
      sleep 1
    done >>"${f}" 2>/dev/null
  ) &
  FIN_TL_PIDS[${f}]=$!
  SR_TL_FILES+=("${f}")
  printf '$ %s\n' "(every 1s) sr_tl_sample ${t} >> $(basename "${f}")   # phase, conditions and the search objects' presence; no spec" >>"${EV}"
}

# sr_register <AC>: a server-side dry-run of the blueprint, then the real server-side apply.
sr_register() {
  expect_allowed "$1" "the ${SR_BP} blueprint passes a server-side dry-run (schema and webhook)" "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f \${SR_FILE}" &&
    expect_allowed "$1" "register the ${SR_BP} blueprint" "k apply --server-side --field-manager=tlm-e2e -f \${SR_FILE}"
}
SR_REG_T=0   # when the blueprint was registered (epoch)
# sr_ensure_registered: for a step run without s2: registers the blueprint and waits for romeo's search.
sr_ensure_registered() {
  if ! sr_registered; then
    note "## s2 did not run: we register ${SR_BP} here"
    sr_register "setup" || return 1
    SR_REG_T="$(date -u +%s)"
  fi
  load_blueprints
  [[ "${SR_ROMEO_DELETED}" -eq 1 ]] && return 0
  wait_until "${SR_WAIT}" "Tenant ${SR_ROMEO} with ${SR_BP}" sr_has_search "${SR_ROMEO}"
}

sr_delete_ours() { # every Tenant with SR_LABEL deleted, the Tenants and namespaces gone
  local names n rc=0
  names="$(k get tenants -l "${SR_LABEL}=true" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)"
  [[ -n "${names}" ]] || return 0
  cmd "k delete tenants -l ${SR_LABEL}=true --wait=false"
  for n in ${names}; do
    wait_until 300 "Tenant ${n} gone" tenant_absent "${n}" || rc=1
    wait_until 60 "namespace tenant-${n} gone" bash -c "! kubectl --context ${CONTEXT} get namespace tenant-${n} >/dev/null 2>&1" || rc=1
  done
  return "${rc}"
}

# sr_unregister_wait: the blueprint deleted, then no SearchService anywhere (the catalog back to eight).
sr_unregister_wait() {
  if sr_registered; then cmd "k delete serviceblueprint ${SR_BP} --wait=false" || return 1; fi
  wait_until "${SR_WAIT}" "no ${SR_KIND} in any namespace" sr_none_anywhere
}

# sr_not_ready_report <tenant>: why a Tenant is not Ready: its phase, its conditions that are not True, and the
# pods of its namespace that are not Ready (names and phases only).
sr_not_ready_report() {
  note "## ${1} is not Ready: phase, conditions not True, pods not Ready"
  printf '$ %s\n' "k get tenant ${1} -o json | jq '<phase, conditions not True>'; k -n tenant-${1} get pods; sr_pod_room" >>"${EV}"
  tenant_json "$1" | jq -r '"  phase \(.status.phase // "-")", (.status.conditions[]?|select(.status != "True")|"  \(.type) \(.status) \(.reason): \(.message // "")")' |
    cut -c1-400 | m8_redact | tee -a "${EV}" >/dev/null
  k -n "tenant-$1" get pods --no-headers 2>&1 | awk '{ split($2, r, "/"); if (r[1] != r[2] || $3 != "Running") print "  pod " $1 " " $2 " " $3 }' | tee -a "${EV}" >/dev/null
  note "  $(sr_pod_room)"
}
# sr_pod_room: the pods the nodes may run, the pods they run, and the room left (kubelet maxPods).
sr_pod_room() {
  local cap used
  cap="$(k get nodes -o json | jq '[.items[].status.allocatable.pods|tonumber]|add')"
  used="$(k get pods -A --field-selector=status.phase!=Succeeded,status.phase!=Failed -o json | jq '[.items[]|select(.spec.nodeName != null)]|length')"
  echo "nodes allow ${cap} pods, ${used} scheduled, room for $((cap - used))"
}

sr_subdomain() { k get tenant "$1" -o jsonpath='{.spec.subdomain}' 2>/dev/null; }

# ---------------------------------------------------------------------------------------------------
# The group

group_search() {
  SEARCH_RAN=1
  sr_setup || { sr_teardown; return 1; }
  [[ -n "${SR_STEPS}" ]] && note "search steps:${SR_STEPS}(s0 and s9 always)"
  sr_step_on s1 && sr_before
  sr_step_on s2 && sr_onboard
  sr_step_on s3 && sr_per_tenant
  sr_step_on s7 && sr_app             # after s3 (tango), before s6 and s4 (romeo)
  sr_step_on s6 && sr_observability   # before s4: it reads romeo's search series
  sr_step_on s4 && sr_deletion
  sr_step_on s5 && sr_unregister
  sr_teardown
  return 0
}

# s0: a clean slate, the operators' identity, the search operator and CRD, the RBAC grant, and romeo (AC 11, 17).
sr_setup() {
  sr_ev_open 40-search-baseline.txt "Baseline: no search blueprint or ${SR_KIND}, the operator pods, the search operator and CRD, the Nexus RBAC grant, romeo Ready (AC 11, 17)"
  local t out bad v rule_src
  mkdir -p "${M}"
  if [[ -z "${M8_RUN_ID}" ]]; then   # bs_setup, hd_setup or fin_setup did this when their group ran first
    : >"${M8_VALUES}"
    chmod 600 "${M8_VALUES}"
    mkdir -p "${M8_LOGS}" && chmod 700 "${M8_LOGS}"
    M8_RUN_ID="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    for t in $(k get tenants -o json 2>/dev/null | jq -r '.items[].spec.admin.email // empty'); do m8_remember email "${t}"; done
  fi
  extract_ca || { check "setup" "root CA extracted" 1; return 1; }
  for t in "${SR_TENANTS[@]}"; do
    m8_remember email "$(m8_email "${t}")"
    m8_remember name "${M8_FIRST[${t}]}"
    m8_remember name "${M8_LAST[${t}]}"
  done
  note "run id ${M8_RUN_ID}; Tenants ${SR_TENANTS[*]} (label ${SR_LABEL}); admins <tenant>-admin-<run id> at example.com"
  note "SR_FILE is nexus/blueprints/extra/search.yaml (NEXUS_DIR=../nexus by default)"

  note "## a clean slate: our Tenants of an earlier run, a search blueprint left registered, any ${SR_KIND}"
  sr_delete_ours
  check "setup" "no Tenant of an earlier run of this group is left" $?
  sr_unregister_wait
  check "setup" "no ${SR_BP} blueprint and no ${SR_KIND} in any namespace (the catalog is the default eight)" $? || return 1
  cmd "k get serviceblueprints"
  load_blueprints

  note "## AC 17: the tenant and ExtendedNamespace operator pods now"
  printf '$ %s\n' "k -n ${OP_NS} get pods -l <tenant operator>,<extended-namespace operator> -o json | jq '<name uid restarts>'" >>"${EV}"
  SR_OPS0="$(sr_op_pods)"
  note "${SR_OPS0}"
  [[ "$(grep -c . <<<"${SR_OPS0}")" -ge 2 ]]
  check "AC 17" "recorded both operators' pods (name, UID, restartCount)" $?

  note "## the search operator and its CRD (installed by the PE before the blueprint, D71)"
  cmd "k -n ${NEXUS_OPERATORS_NS} get deploy ${SR_OPERATOR} -o jsonpath='{.status.conditions[?(@.type==\"Available\")].status}{\"\\n\"}'"
  [[ "$(k -n "${NEXUS_OPERATORS_NS}" get deploy "${SR_OPERATOR}" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)" == True ]]
  check "setup" "deploy/${SR_OPERATOR} in ${NEXUS_OPERATORS_NS} is Available" $? || return 1
  cmd "k get crd ${SR_RESOURCE} -o jsonpath='{.status.conditions[?(@.type==\"Established\")].status}{\"\\n\"}'"
  [[ "$(k get crd "${SR_RESOURCE}" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null)" == True ]]
  check "setup" "CRD ${SR_RESOURCE} is Established" $? || return 1

  note "## AC 11: the tenant operator may manage ${SR_RESOURCE%%.*}, and only through Nexus's RBAC file"
  bad=0
  for v in create patch delete; do
    out="$(k auth can-i "${v}" "${SR_RESOURCE}" --as="${OP_SA_USER}" -n "tenant-${SR_ROMEO}" 2>&1)"
    printf '$ k auth can-i %s %s --as=%s -n tenant-%s\n  %s\n' "${v}" "${SR_RESOURCE}" "${OP_SA_USER}" "${SR_ROMEO}" "${out}" | tee -a "${EV}" >/dev/null
    [[ "${out}" == yes ]] || bad=1
  done
  out="$(k auth can-i get "${SR_RESOURCE}" --subresource=status --as="${OP_SA_USER}" -n "tenant-${SR_ROMEO}" 2>&1)"
  printf '$ k auth can-i get %s --subresource=status --as=%s -n tenant-%s\n  %s\n' "${SR_RESOURCE}" "${OP_SA_USER}" "${SR_ROMEO}" "${out}" | tee -a "${EV}" >/dev/null
  [[ "${out}" == yes ]] || bad=1
  [[ "${bad}" -eq 0 ]]
  check "AC 11" "${OP_SA_USER} can create, patch and delete ${SR_RESOURCE%%.*} and get their status" $?
  printf '$ %s\n' "k get clusterrole ${SR_NEXUS_ROLE} ${SR_TLM_ROLE} -o json | jq '<rules naming ${SR_RESOURCE%%.*}, or nexus.quantaspace.com or * groups>'" >>"${EV}"
  rule_src="$(k get clusterrole "${SR_NEXUS_ROLE}" -o json | jq -r --arg r "${SR_RESOURCE%%.*}" '[.rules[]|select((.resources // [])|index($r) or index($r + "/status"))|.resources[]|select(startswith($r))]|unique|join(",")')"
  out="$(k get clusterrole "${SR_TLM_ROLE}" -o json | jq -r --arg r "${SR_RESOURCE%%.*}" '[.rules[]|select(((.apiGroups // [])|index("nexus.quantaspace.com") or index("*")) or ((.resources // [])|map(startswith($r))|any))]|length')"
  note "  ${SR_NEXUS_ROLE}: ${rule_src:-none}; ${SR_TLM_ROLE} rules naming the Nexus group, * or ${SR_RESOURCE%%.*}: ${out}"
  printf '$ %s\n' "grep -cE '^ +- ${SR_RESOURCE%%.*}(/status)?\$' \${NEXUS_DIR}/deploy/tlm/tenant-operator-rbac.yaml" >>"${EV}"
  v="$(grep -cE "^ +- ${SR_RESOURCE%%.*}(/status)?\$" "${SR_NEXUS_RBAC}" 2>/dev/null)"
  note "  ${v:-0}"
  [[ "${rule_src}" == "${SR_RESOURCE%%.*},${SR_RESOURCE%%.*}/status" && "${out}" == 0 && "${v}" -eq 2 ]]
  check "AC 11" "the grant comes from ${SR_NEXUS_ROLE} (nexus deploy/tlm/tenant-operator-rbac.yaml); TLM's own ${SR_TLM_ROLE} names neither the Nexus group nor ${SR_RESOURCE%%.*}" $?

  note "## ${SR_ROMEO}: a default free Tenant (plus video-calls, maxParticipants 2) created before the blueprint is registered"
  sr_create "setup" "${SR_ROMEO}" free "${SR_ROMEO_FEATURES}" || return 1
  wait_until "${READY_TIMEOUT}" "Tenant ${SR_ROMEO} Ready" tenant_ready "${SR_ROMEO}"
  check "setup" "${SR_ROMEO} (default free catalog) reaches TenantReady=True" $? || return 1
  m8_status "${SR_ROMEO}"
  note "## ${SR_ROMEO}'s child CRs, HTTPRoutes, BackendTLSPolicies and Secrets (names and resourceVersions; Secrets by jsonpath)"
  printf '$ %s\n' "for r in <child kinds> httproutes backendtlspolicies secrets; do k -n tenant-${SR_ROMEO} get \$r -o 'jsonpath={range .items[*]}{.metadata.name} {.metadata.resourceVersion}{\"\\n\"}{end}'; done" >>"${EV}"
  SR_SNAP0="$(sr_snapshot "${SR_ROMEO}")"
  note "${SR_SNAP0}"
  [[ "$(grep -c . <<<"${SR_SNAP0}")" -ge 10 ]] && [[ -z "$(sr_rule_lines "$(route_rules_table "${SR_ROMEO}")")" ]]
  check "setup" "snapshot of ${SR_ROMEO}: $(grep -c . <<<"${SR_SNAP0}") objects, none of them search's" $?
  return 0
}

# s1: before registration: no TLM product change, no route, an unknown feature (AC 3, 13).
sr_before() {
  sr_ev_open 41-search-before.txt "Before registration: the TLM diff, /search unrouted, features.search unknown (AC 3, 13)"
  local paths p bad="" c m pth s a f
  note "## AC 3: the paths changed since ${SR_BASE} (committed, uncommitted and untracked)"
  printf '$ %s\n' "{ git diff --name-only ${SR_BASE}; git ls-files --others --exclude-standard; } | sort -u" >>"${EV}"
  paths="$({ git -C "${ROOT}" diff --name-only "${SR_BASE}"; git -C "${ROOT}" ls-files --others --exclude-standard; } | sort -u)"
  note "${paths:-  (none)}"
  while IFS= read -r p; do [[ -z "${p}" ]] || ac3_path_ok "${p}" || bad+="${p} "; done <<<"${paths}"
  [[ -n "${paths}" && -z "${bad}" ]]
  check "AC 3" "every changed path is a test, testdata, e2e, walkthrough, coverage script, Makefile, README or doc path; nothing under api/, config/, deploy/ (except the kind node config) or non-test operators/" $? "${bad}"

  note "## AC 13: /search before registration"
  expect_envoy_404 "AC 13" "${SR_ROMEO}" GET "${SR_PATH}"
  note "## the routed cases on ${SR_ROMEO} before registration (s2 compares)"
  SR_ROUTES0=""
  printf '$ %s\n' "for each ROUTE_CASES case: gw_answer ${SR_ROMEO} <method> <path>   # code/x-nexus-service" >>"${EV}"
  bad=""
  for c in "${ROUTE_CASES[@]}"; do
    read -r m pth s <<<"${c}"
    a="$(gw_answer "${SR_ROMEO}" "${m}" "${pth}")"
    SR_ROUTES0+="${m} ${pth} ${a}"$'\n'
    note "  ${m} ${pth} -> ${a}"
    [[ "${a}" == "$(route_want "${m}" "${pth}" "${s}")" ]] || bad+="${m} ${pth} "
  done
  [[ -z "${bad}" ]]
  check "AC 13" "every routed case answers as before the milestone (${#ROUTE_CASES[@]} cases)" $? "${bad}"

  note "## AC 13: Tenant ${SR_SIERRA} with features.search, before the blueprint exists"
  f="${SR_SIERRA}-search.json"
  doc "${f}" "$(sr_tenant_doc "${SR_SIERRA}" free '{"search":{"enabled":true}}')"
  deny_create "AC 13" tenant T-feature-unknown "Tenant ${SR_SIERRA} with features.search before registration" tenants "${f}" "$(m_unknown "${SR_BP}")"
  tenant_absent "${SR_SIERRA}"
  check "AC 13" "${SR_SIERRA} does not exist" $?
}

# s2: register the blueprint; romeo and every eligible Tenant pick it up; only additions (AC 10, 14, 15, 16).
sr_onboard() {
  sr_ev_open 42-search-register.txt "Registering ${SR_BP}: romeo's timeline, its route, the additive change, every eligible Tenant (AC 10, 14, 15, 16)"
  local tl="${TMP}/sr-tl-${SR_ROMEO}" t0 rc first cr pg rules snap1 changed added c m pth s a want bad="" others t
  cmd "k get serviceblueprints --no-headers | wc -l"
  [[ "$(k get serviceblueprints --no-headers 2>/dev/null | wc -l)" -eq 8 ]] && ! sr_registered
  check "setup" "the catalog holds the default eight blueprints, without ${SR_BP}" $?
  sr_tl_start "${tl}" "${SR_ROMEO}"
  sleep 2
  sr_register "AC 10" || { fin_tl_stop "${tl}"; return 0; }
  t0="$(date -u +%s)" SR_REG_T="$(date -u +%s)"
  cmd "k get serviceblueprint ${SR_BP} -o jsonpath='{.spec.target.kind} {.spec.dependsOn} {.spec.eligibility.plans} {.spec.defaultEnablement} {.spec.ingress}{\"\\n\"}'"
  load_blueprints
  [[ "${BP_RESOURCE[${SR_BP}]:-}" == "${SR_RESOURCE}" ]]
  check "AC 10" "the blueprint's target ${SR_KIND} resolves to ${SR_RESOURCE} through API discovery" $?

  wait_until "${SR_WAIT}" "${SR_ROMEO}: ${SR_KIND}, ${SR_COND}=True, route and policy, TenantReady" sr_has_search "${SR_ROMEO}"
  rc=$?
  check "AC 14" "within ${SR_WAIT}s of registration ${SR_ROMEO} has search in its ExtendedNamespace, its ${SR_KIND}, ${SR_COND}=True, the route and policy, and is Ready ($(($(date -u +%s) - t0))s)" "${rc}"
  sleep 3
  fin_tl_stop "${tl}"
  fin_tl_print "${tl}"
  for c in "ens=yes" "cert=True" "cr=[0-9]" "sr=True" "route=yes" "btp=yes"; do
    first="$(tl_first_at "${tl}" "tenant/${SR_ROMEO}" " ${c}")"
    note "  first ${c%%=*} (${c}): ${first:-never}${first:+, $(($(epoch "${first}") - t0))s after the apply}"
  done
  tl_never "${tl}" "tenant/${SR_ROMEO}" '^phase=Degraded '
  check "AC 14" "${SR_ROMEO}'s phase was never Degraded during the change (sampled every second)" $?
  m8_status "${SR_ROMEO}"
  cr="$(k -n "tenant-${SR_ROMEO}" get "${SR_RESOURCE}" "${SR_BP}" -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)"
  pg="$(tenant_json "${SR_ROMEO}" | jq -r --arg t "${SR_DEP_COND}" '[.status.conditions[]?|select(.type==$t and .status=="True")][0].lastTransitionTime // ""')"
  note "  ${SR_KIND} created ${cr:-never}; ${SR_DEP_COND}=True since ${pg:-never}"
  sr_not_before "${pg}" "${cr}"
  check "AC 14" "the ${SR_KIND} was created no earlier than ${SR_DEP_COND}=True (dependsOn: $(k get serviceblueprint "${SR_BP}" -o jsonpath='{.spec.dependsOn}' 2>/dev/null))" $?

  note "## AC 14: the route"
  cmd "k -n tenant-${SR_ROMEO} get httproutes.gateway.networking.k8s.io,backendtlspolicies.gateway.networking.k8s.io"
  printf '$ %s\n' "route_rules_table ${SR_ROMEO} | grep '^${SR_BP}: '" >>"${EV}"
  rules="$(sr_rule_lines "$(route_rules_table "${SR_ROMEO}")")"
  note "  ${rules:-none}"
  [[ "${rules}" == "${SR_RULE}" ]] && btp_exists "${SR_ROMEO}" "${SR_BP}"
  check "AC 14" "one HTTPRoute tenant-${SR_ROMEO}/${SR_BP} with exactly the rule Exact ${SR_PATH} -> ${SR_BP}:8443, and its BackendTLSPolicy" $?
  [[ "$(cond "${SR_ROMEO}" TenantReady status)" == True ]]
  check "AC 14" "${SR_ROMEO} TenantReady=True" $?

  note "## AC 15: routing"
  expect_answer_stable "AC 15" "${SR_ROMEO}" GET "${SR_PATH}?q=hello" "${SR_BP}"
  SR_HITS=1
  expect_envoy_404 "AC 15" "${SR_ROMEO}" GET "${SR_PATH}/"
  expect_envoy_404 "AC 15" "${SR_ROMEO}" GET "${SR_PATH}x"
  printf '$ %s\n' "for each ROUTE_CASES case: gw_answer ${SR_ROMEO} <method> <path>   # code/x-nexus-service" >>"${EV}"
  for c in "${ROUTE_CASES[@]}"; do
    read -r m pth s <<<"${c}"
    a="$(gw_answer "${SR_ROMEO}" "${m}" "${pth}")"
    want="$(route_want "${m}" "${pth}" "${s}")"
    note "  ${m} ${pth} -> ${a}"
    [[ "${a}" == "${want}" ]] || bad+="${m} ${pth} "
    [[ -z "${SR_ROUTES0}" ]] || grep -qxF "${m} ${pth} ${a}" <<<"${SR_ROUTES0}" || bad+="(changed) ${m} ${pth} "
  done
  [[ -z "${bad}" ]]
  check "AC 15" "every earlier routed case answers as before registration${SR_ROUTES0:+ (compared with s1)}" $? "${bad}"

  note "## AC 16: the change is additive (s0's resourceVersions)"
  printf '$ %s\n' "sr_snapshot ${SR_ROMEO}   # as in s0, now with the ${SR_BP} kind" >>"${EV}"
  snap1="$(sr_snapshot "${SR_ROMEO}")"
  changed="$(sr_changed "${SR_SNAP0}" "${snap1}")"
  added="$(LC_ALL=C comm -13 <(LC_ALL=C sort -u <<<"${SR_SNAP0}") <(LC_ALL=C sort -u <<<"${snap1}") | sed -E 's/ rv=.*//' | tr '\n' ' ')"
  note "  new objects: ${added:-none}"
  note "  changed or gone: ${changed:-none}"
  [[ -n "${SR_SNAP0}" && -z "${changed}" ]]
  check "AC 16" "none of ${SR_ROMEO}'s $(grep -c . <<<"${SR_SNAP0}") earlier child CRs, HTTPRoutes, BackendTLSPolicies or Secrets changed resourceVersion" $? "${changed}"
  [[ -z "$(LC_ALL=C comm -13 <(LC_ALL=C sort -u <<<"${SR_SNAP0}") <(LC_ALL=C sort -u <<<"${snap1}") | grep -vE "$(sr_own_re)")" ]]
  check "AC 16" "every new object is one of search's own (${SR_BP}, ${SR_BP}-tls, its Helm release)" $?

  note "## AC 16: every other eligible Tenant picks up ${SR_BP} within ${SR_WAIT}s of registration"
  printf '$ %s\n' "k get tenants -o json | jq --argjson plans <eligibility.plans> --argjson deps <dependsOn> \"\${JQ_SR_ELIGIBLE}\"" >>"${EV}"
  others="$(sr_eligible "${SR_ROMEO}" | tr '\n' ' ')"
  note "  ${others:-none}"
  for t in ${others}; do
    wait_until "$(sr_left "${t0}")" "Tenant ${t} with ${SR_BP}" sr_has_search "${t}"
    check "AC 16" "${t} has the ${SR_KIND}, ${SR_COND}=True, the route and policy, and is Ready, within ${SR_WAIT}s of registration ($(($(date -u +%s) - t0))s)" $?
  done
}

# s3: per-tenant control and the subscription plan (AC 12, 18).
sr_per_tenant() {
  sr_ev_open 43-search-per-tenant.txt "Per-tenant control: ${SR_SIERRA} opts out then in; ${SR_TANGO} on subscription; quotas (AC 12, 18)"
  local t0 j r t n
  sr_ensure_registered
  check "setup" "${SR_BP} is registered" $? || return 0
  note "  $(sr_pod_room)   # a free Tenant with search runs about 9 pods, a subscription one about 22"
  sr_create "AC 18" "${SR_SIERRA}" free "{\"${SR_BP}\":{\"enabled\":false}}"
  sr_create "AC 18" "${SR_TANGO}" subscription '{}'
  for t in "${SR_SIERRA}" "${SR_TANGO}"; do
    wait_until "${READY_TIMEOUT}" "Tenant ${t} Ready" tenant_ready "${t}"
    check "setup" "${t} reaches TenantReady=True" $? || { sr_not_ready_report "${t}"; return 0; }
  done

  note "## AC 18: ${SR_SIERRA} opted out"
  printf '$ %s\n' "sr_ns_leftovers ${SR_SIERRA}   # the search CR, route, policy, ServiceAccount, Role, RoleBinding, Certificate, ExtendedNamespace entry" >>"${EV}"
  r="$(sr_ns_leftovers "${SR_SIERRA}" | tr '\n' ' ')"
  note "  ${r:-none}"
  [[ -z "${r}" ]]
  check "AC 18" "${SR_SIERRA} (features.${SR_BP}.enabled=false) has no ${SR_KIND}, no route and no search entry" $?
  expect_envoy_404 "AC 18" "$(sr_subdomain "${SR_SIERRA}")" GET "${SR_PATH}?q=hello"
  note "## AC 18: ${SR_SIERRA} opts in"
  cmd "k patch tenant ${SR_SIERRA} --type=merge -p '{\"spec\":{\"features\":{\"${SR_BP}\":{\"enabled\":true}}}}'"
  t0="$(date -u +%s)"
  wait_until "${SR_WAIT}" "Tenant ${SR_SIERRA} with ${SR_BP}" sr_has_search "${SR_SIERRA}"
  check "AC 18" "${SR_SIERRA} gets ${SR_BP} within ${SR_WAIT}s of opting in ($(($(date -u +%s) - t0))s)" $?
  expect_answer_stable "AC 18" "$(sr_subdomain "${SR_SIERRA}")" GET "${SR_PATH}?q=hello" "${SR_BP}"

  note "## AC 18: ${SR_TANGO} on subscription"
  wait_until "${SR_WAIT}" "Tenant ${SR_TANGO} with ${SR_BP}" sr_has_search "${SR_TANGO}"
  check "AC 18" "${SR_TANGO} has ${SR_BP}" $?
  cmd "k -n tenant-${SR_TANGO} get ${SR_RESOURCE} ${SR_BP} -o jsonpath='{.spec}{\"\\n\"}'"
  j="$(k -n "tenant-${SR_TANGO}" get "${SR_RESOURCE}" "${SR_BP}" -o json 2>/dev/null)"
  jq -e '.spec.replicaCount==2 and .spec.autoscaling.enabled==true and .spec.podDisruptionBudget.enabled==true' <<<"${j}" >/dev/null 2>&1
  check "AC 18" "the ${SR_KIND} spec on ${SR_TANGO}: replicaCount 2, autoscaling on, a PodDisruptionBudget" $?
  cmd "k -n tenant-${SR_TANGO} get horizontalpodautoscalers.autoscaling,poddisruptionbudgets.policy ${SR_BP}" >/dev/null
  k -n "tenant-${SR_TANGO}" get horizontalpodautoscalers.autoscaling "${SR_BP}" >/dev/null 2>&1 && k -n "tenant-${SR_TANGO}" get poddisruptionbudgets.policy "${SR_BP}" >/dev/null 2>&1
  check "AC 18" "the chart rendered an HPA and a PDB named ${SR_BP} in tenant-${SR_TANGO}" $?
  # shellcheck disable=SC2016
  wait_until 180 "2 Ready ${SR_BP} pods in tenant-${SR_TANGO}" bash -c '[[ "$(kubectl --context "$0" -n "$1" get pods -l "$2" -o json | jq "[$3]|length")" -ge 2 ]]' \
    "${CONTEXT}" "tenant-${SR_TANGO}" "${SR_POD_SELECTOR}" "${JQ_READY_PODS}"
  check "AC 18" "2 ${SR_BP} pods are Ready on ${SR_TANGO}" $?
  cmd "k -n tenant-${SR_TANGO} get pods -l ${SR_POD_SELECTOR}"

  note "## AC 12: quotas with search, on both plans (the rendered search Deployment, then used against hard)"
  for t in "${SR_ROMEO}" "${SR_SIERRA}" "${SR_TANGO}"; do
    k get tenant "${t}" >/dev/null 2>&1 || continue
    cmd "k -n tenant-${t} get deploy ${SR_BP} -o jsonpath='replicas={.spec.replicas} resources={.spec.template.spec.containers[*].resources}{\"\\n\"}'"
    printf '$ %s\n' "k -n tenant-${t} get resourcequota -o json | quota_report   # used against hard, per key" >>"${EV}"
    r="$(k -n "tenant-${t}" get resourcequota -o json | quota_report)"
    n=$?
    note "${r}"
    check "AC 12" "tenant-${t} ($(k get tenant "${t}" -o jsonpath='{.spec.plan}') plan, with ${SR_BP}): every ResourceQuota used is within hard" "${n}"
  done
}

# s6: search metrics in Prometheus and the nexus-services dashboard (AC 21). Run before s4, which deletes romeo.
sr_observability() {
  sr_ev_open 46-search-observability.txt "Search metrics: Prometheus and the nexus-services dashboard, with no platform change (AC 21)"
  local v q res i
  sr_ensure_registered
  check "setup" "${SR_ROMEO} has ${SR_BP}" $? || return 0
  if [[ "${SR_HITS}" -eq 0 ]]; then
    note "## s2 did not run: 10 search requests to ${SR_ROMEO} here"
    printf '$ %s\n' "for i in \$(seq 10); do gw_answer ${SR_ROMEO} GET '${SR_PATH}?q=hello'; done" >>"${EV}"
    for i in $(seq 10); do gw_answer "${SR_ROMEO}" GET "${SR_PATH}?q=hello" >/dev/null; done
    SR_HITS=1
  fi
  scrape_now "tenant-${SR_ROMEO}"
  v="$(prom_rec "sum(http_requests_total{service=\"${SR_BP}\",tenant=\"${SR_ROMEO}\"})" 2>/dev/null)"
  counter_rose 0 "${v}" 10
  check "AC 21" "Prometheus has http_requests_total{service=\"${SR_BP}\",tenant=\"${SR_ROMEO}\"}: ${v} requests (at least the 10 we sent)" $?
  printf '$ %s\n' "promq 'sum by (method, route, code) (http_requests_total{service=\"${SR_BP}\",tenant=\"${SR_ROMEO}\"})'" >>"${EV}"
  res="$(promq "sum by (method, route, code) (http_requests_total{service=\"${SR_BP}\",tenant=\"${SR_ROMEO}\"})" | jq -r '.data.result[]|"\(.metric.method) \(.metric.route) \(.metric.code) \(.value[1])"')"
  note "${res:-  none}"
  v="$(route_code GET "${SR_PATH}?q=hello" "${SR_BP}")"
  grep -q "^GET ${SR_PATH} ${v} " <<<"${res}" && ! grep -q '?' <<<"${res}"
  check "AC 21" "the series carries the route template GET ${SR_PATH} with code ${v} (our anonymous requests), and no query string in any label" $?

  note "## AC 21: the nexus-services dashboard's request-rate query (nexus deploy/dashboards/nexus-services.json)"
  if k -n "${OBS_NS}" get configmap "${SR_DASHBOARD_CM}" >/dev/null 2>&1; then
    printf '$ %s\n' "k -n ${OBS_NS} get configmap ${SR_DASHBOARD_CM} -o json | jq '.data[\"nexus-services.json\"]|fromjson' | diff - <the file>" >>"${EV}"
    diff <(k -n "${OBS_NS}" get configmap "${SR_DASHBOARD_CM}" -o json | jq -S '.data["nexus-services.json"]|fromjson') <(jq -S . "${SR_DASHBOARD}") >/dev/null
    check "AC 21" "the dashboard Grafana loads (ConfigMap ${SR_DASHBOARD_CM}) is the file's, unchanged by M10" $?
  else
    note "  ConfigMap ${OBS_NS}/${SR_DASHBOARD_CM} is not installed on this cluster (nexus make dashboards); we run the file's query"
  fi
  q="$(sr_dash_query "${SR_DASHBOARD}" "${SR_ROMEO}")"
  printf '$ %s\n' "promq '${q}' | jq -r '.data.result[].metric.service'" >>"${EV}"
  res="$(promq "${q}" 2>/dev/null | jq -r '.data.result[].metric.service' 2>/dev/null | sort | tr '\n' ' ')"
  note "  ${res:-none}"
  [[ -n "${q}" && " ${res} " == *" ${SR_BP} "* ]]
  check "AC 21" "the dashboard's request-rate panel, for tenant ${SR_ROMEO} and every service, returns a ${SR_BP} series" $?
}

# s4: deleting romeo with search; the M9 collector's verdict for SearchService/search (AC 19).
sr_deletion() {
  sr_ev_open 44-search-deletion.txt "Deleting ${SR_ROMEO} with ${SR_BP}: the ${SR_KIND}'s uninstall finalizer clears (AC 19)"
  local FIN_TD_EVIDENCE=44-search-deletion.txt FIN_TD_MARKER="# ---- e2e group search: m09-collect-teardown-logs.sh"
  local t0 rc p f v fins
  sr_ensure_registered
  check "setup" "${SR_ROMEO} has ${SR_BP}" $? || return 0
  fins="$(k -n "tenant-${SR_ROMEO}" get "${SR_RESOURCE}" "${SR_BP}" -o jsonpath='{.metadata.finalizers}')"
  cmd "k -n tenant-${SR_ROMEO} get ${SR_RESOURCE} ${SR_BP} -o jsonpath='{.metadata.finalizers}{\"\\n\"}'"
  [[ "${fins}" == *"${SR_HELM_FINALIZER}"* ]]
  check "setup" "the ${SR_KIND} carries ${SR_HELM_FINALIZER}" $?
  fin_td_start "${SR_ROMEO}"
  sleep 2
  cmd "k delete tenant ${SR_ROMEO} --wait=false"
  t0="$(date -u +%s)"
  fin_td_finish "${SR_ROMEO}"
  rc="$(cat "$(fin_td_dir "${SR_ROMEO}")/rc" 2>/dev/null || echo none)"
  read -r p f <<<"$(td_verdicts "${EV}" "${FIN_TD_MARKER}")"
  v="$(td_object_verdict "${EV}" "${FIN_TD_MARKER}" "${SR_KIND}/${SR_BP}")"
  note "  collector exit ${rc}; ${p} PASS, ${f} FAIL object verdicts; ${SR_KIND}/${SR_BP}: ${v}"
  [[ "${v}" == PASS ]]
  check "AC 19" "${SR_KIND}/${SR_BP}'s ${SR_HELM_FINALIZER} cleared with a PASS verdict from m09-collect-teardown-logs.sh" $?
  [[ "${rc}" == 0 && "${f}" -eq 0 ]]
  check "AC 19" "every object of tenant-${SR_ROMEO} passed (M9 AC 13 regression): exit ${rc}, ${p} PASS, ${f} FAIL" $?
  wait_until "$(sr_left "${t0}")" "Tenant ${SR_ROMEO} gone" tenant_absent "${SR_ROMEO}"
  check "AC 19" "${SR_ROMEO} is gone within ${SR_WAIT}s of the delete ($(($(date -u +%s) - t0))s)" $? && SR_ROMEO_DELETED=1
  ! k get namespace "tenant-${SR_ROMEO}" >/dev/null 2>&1
  check "AC 19" "namespace tenant-${SR_ROMEO} is gone" $?
}

# s5: unregistering prunes every search object from every Tenant; nothing else changes (AC 20).
sr_unregister() {
  sr_ev_open 45-search-unregister.txt "Unregistering ${SR_BP}: every search object pruned from every Tenant, the rest unchanged (AC 20)"
  local t t0 tenants after changed left
  sr_ensure_registered
  check "setup" "${SR_BP} is registered" $? || return 0
  tenants="$(k get tenants -o json | jq -r '.items[]|select(.metadata.deletionTimestamp==null)|.metadata.name' | tr '\n' ' ')"
  note "  Tenants: ${tenants}"
  declare -A before=()
  for t in ${tenants}; do before[${t}]="$(sr_snapshot "${t}")"; done
  printf '$ %s\n' "sr_snapshot <each Tenant>   # names and resourceVersions" >>"${EV}"
  cmd "k delete serviceblueprint ${SR_BP}"
  t0="$(date -u +%s)"
  for t in ${tenants}; do
    wait_until "$(sr_left "${t0}")" "Tenant ${t} without any search object, Ready" sr_no_search "${t}"
    left="$(sr_ns_leftovers "${t}" | tr '\n' ' ')"
    check "AC 20" "${t}: no ${SR_KIND}, route, policy, ServiceAccount, Role, RoleBinding, Certificate or ExtendedNamespace entry for ${SR_BP}, and Ready, within ${SR_WAIT}s ($(($(date -u +%s) - t0))s)" $? "${left}"
  done
  wait_until 60 "no ${SR_KIND} in any namespace" sr_none_anywhere
  check "AC 20" "no ${SR_KIND} is left in any namespace" $?
  cmd "k get serviceblueprints --no-headers | wc -l"
  load_blueprints
  for t in ${tenants}; do
    after="$(sr_snapshot "${t}")"
    changed="$(sr_changed "${before[${t}]}" "${after}" "$(sr_own_re)")"
    [[ -n "${before[${t}]}" && -z "${changed}" ]]
    check "AC 20" "${t}: no other child CR, HTTPRoute, BackendTLSPolicy or Secret changed resourceVersion ($(grep -cvE "$(sr_own_re)" <<<"${before[${t}]}") objects)" $? "${changed}"
    expect_envoy_404 "AC 20" "$(sr_subdomain "${t}")" GET "${SR_PATH}?q=hello"
  done
}

# ---------------------------------------------------------------------------------------------------
# s7, the app (Addendum A.5: AC 32 to 38, 43). The contract we test against (A.1, A.2); each can be overridden.

APP_WS_SECONDS="${E2E_APP_WS_SECONDS:-2}"                                     # AC 36: a frame within this of the POST
APP_WS_CLIENTS="${E2E_APP_WS_CLIENTS:-4}"                                     # AC 36: clients on tango's replicas
APP_WS_MAX_CLIENTS="${E2E_APP_WS_MAX_CLIENTS:-8}"                             # AC 36: more, until both replicas have one
APP_MAX_PARTICIPANTS=2                                                        # SR_ROMEO_FEATURES' maxParticipants
APP_MSG_DB="${E2E_APP_MSG_DB:-messaging}"                                     # pg-messaging-app's CNPG database
APP_RT_BP="${E2E_APP_RT_BP:-realtime-gateway}"
APP_RT_METRIC="${E2E_APP_RT_METRIC:-nexus_realtime_connections}"
APP_SERVICES=(auth workspace messaging realtime-gateway video-calls search notification)   # AC 43: whose logs we scan
declare -A APP_JWT=() APP_AUTH_H=()   # tenant -> private file: its admin's JWT; the "Authorization: Bearer" line
APP_WS_PIDS=()                        # our websocket clients (curl), stopped by app_ws_stop and m10_cleanup
APP_T0=""                             # when s7 began (ISO): the window of the logs and spans AC 43 scans
APP_NONCE=""                          # our search word (in romeo's message text); registered, never shown
APP_HDR_MISSING=""                    # authenticated answers without X-Nexus-Service (AC 32)
APP_B="" APP_H="" AC_CODE="" AC_SVC=""

# app_nonce: 12 random lowercase letters: one lexeme for to_tsvector('simple'), so a search for it finds our message.
app_nonce() { LC_ALL=C tr -dc 'a-z' </dev/urandom 2>/dev/null | head -c 12; }

# private_file <path>: an empty file only we can read, before anything secret goes in.
private_file() { : >"$1" && chmod 600 "$1"; }

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }   # < bytes: base64url without padding

# app_forge <none|badsig> < JWT: a token every service must refuse (AC 33). none: header {"alg":"none"}, the same
# claims, an empty signature. badsig: the first signature character changed (the last one carries padding bits, so
# changing it may not change the signature).
app_forge() {
  local j h p sig c
  j="$(tr -d '\n')"
  IFS=. read -r h p sig <<<"${j}"
  [[ -n "${h}" && -n "${p}" && -n "${sig}" ]] || return 1
  case "$1" in
    none) printf '%s.%s.\n' "$(printf '%s' '{"alg":"none","typ":"JWT"}' | b64url)" "${p}" ;;
    badsig) c="${sig:0:1}"; [[ "${c}" == A ]] && c=B || c=A; printf '%s.%s.%s\n' "${h}" "${p}" "${c}${sig:1}" ;;
    *) return 1 ;;
  esac
}

# app_claims < JWT: its claims as compact JSON (the middle part, base64url).
app_claims() {
  local p
  p="$(tr -d '\n' | cut -d. -f2 | tr '_-' '/+')"
  while ((${#p} % 4)); do p+="="; done
  base64 -d <<<"${p}" 2>/dev/null | jq -c . 2>/dev/null
}
# The claims A.1 fixes, for <tenant>; no email or name (PII) among them.
JQ_APP_CLAIMS='.iss=="nexus-auth" and .aud=="nexus" and .tenant==$t and (.sub|type)=="string" and (.exp - .iat) > 0
  and ([keys[]|select(test("mail|name"; "i"))]|length==0)'

# WS_PY <frames file> <message id>: the websocket client's output (frames, back to back) holds a message.created
# frame for that message. Parse errors (a frame still being written) are skipped, not fatal.
WS_PY='import json, sys
data = open(sys.argv[1], encoding="utf-8", errors="replace").read()
want, dec, i, ok = sys.argv[2], json.JSONDecoder(), 0, False
while i < len(data):
    j = data.find("{", i)
    if j < 0:
        break
    try:
        v, i = dec.raw_decode(data, j)
    except ValueError:
        i = j + 1
        continue
    if not isinstance(v, dict) or v.get("type") != "message.created":
        continue
    m = v.get("message")
    if isinstance(m, dict) and m.get("id") == want:
        ok = True
sys.exit(0 if ok else 1)'
app_ws_got() { python3 -I -c "${WS_PY}" "$1" "$2" 2>/dev/null; }

# app_now_ms: a monotonic clock in ms (10 ms steps), from /proc/uptime. The wall clock can step under a VM's time
# sync, which once made a frame arrive "-592 ms" after its POST.
app_now_ms() { local u; read -r u _ </proc/uptime && echo $((10#${u/./} * 10)); }
# app_ws_wait <POST time, app_now_ms> <message id> <frames file ...>: polls every 0.1s until every client has the frame, or
# APP_WS_SECONDS + 1 have passed. Prints "<file name>=<ms after the POST>|none" per client; fails unless every
# client got it within APP_WS_SECONDS.
app_ws_wait() {
  local t0="$1" id="$2" f now end bad=0 out=""
  shift 2
  local -A at=()
  end=$((t0 + (APP_WS_SECONDS + 1) * 1000))
  while :; do
    for f in "$@"; do
      [[ -n "${at[${f}]:-}" ]] && continue
      app_ws_got "${f}" "${id}" && at[${f}]=$(($(app_now_ms) - t0))
    done
    [[ ${#at[@]} -eq $# ]] && break
    (($(app_now_ms) < end)) || break
    sleep 0.1
  done
  for f in "$@"; do
    out+="$(basename "${f}")=${at[${f}]:-none} "
    [[ -n "${at[${f}]:-}" ]] && ((at[${f}] <= APP_WS_SECONDS * 1000)) || bad=1
  done
  printf '%s\n' "${out% }"
  return "${bad}"
}

# app_show <answer file>: what we record of an answer: an {"error":"<code>"} body as it is, else its keys only
# (messages and search results carry our text, the login answer the JWT).
app_show() {
  jq -r 'if type=="object" and (keys==["error"]) and (.error|type)=="string" and (.error|test("^[a-z_]+$")) then tojson
    elif type=="object" then "{" + (keys_unsorted|join(", ")) + "}" else type end' "$1" 2>/dev/null || echo "(no JSON, $(wc -c <"$1" 2>/dev/null || echo 0) bytes)"
}

# app_shown_path <path>: the path as we record it, our search word replaced.
app_shown_path() { local p="$1"; [[ -n "${APP_NONCE}" ]] && p="${p//${APP_NONCE}/<our word>}"; printf '%s' "${p}"; }

# app_hygiene_scan <file ...>: "file:line kind" for every line holding a registered value (leak_scan: setup tokens,
# passwords, JWTs, our message texts and search word), secret-looking content (secret_scan) or a bearer JWT
# ("Bearer ey", or eyJ<header>.<claims>); never the line or the value.
app_hygiene_scan() {
  {
    leak_scan "$@"
    secret_scan "$@" | sed 's/$/ secret-like/'
    grep -nHE "${APP_JWT_RE}" -- "$@" 2>/dev/null | cut -d: -f1,2 | sed 's/$/ bearer-or-jwt/'
  } | sort -u
}
APP_JWT_RE='Bearer +ey|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}'   # also a two-part (alg none) token; secret_scan wants three

# ---------------------------------------------------------------------------------------------------
# s7 cluster helpers

# app_call <tenant> <method> <path> [JSON body file] [auth]: one request to https://<tenant>.<domain><path>. auth is
# a tenant whose admin's JWT we send (the default: <tenant>), a header file (/...), or none. Sets AC_CODE and AC_SVC
# (X-Nexus-Service); the answer is in APP_B and its headers in APP_H (private). Records the command with file
# placeholders: the JWT goes through curl's -H @file, the body through --json @file, never on a command line.
app_call() {
  local host="$1.${ROOT_DOMAIN}" auth="${5:-$1}" args=() shown=""
  APP_B="${TMP}/app.b" APP_H="${TMP}/app.h"
  if [[ -n "${4:-}" ]]; then args+=(--json "@$4"); shown=" --json @<$(basename "$4")>"; fi
  case "${auth}" in
    none) ;;
    /*) args=(-H "@${auth}" "${args[@]}"); shown=" -H @<$(basename "${auth}")>${shown}" ;;
    *) args=(-H "@${APP_AUTH_H[${auth}]:-/dev/null}" "${args[@]}"); shown=" -H @<${auth}'s bearer header>${shown}" ;;
  esac
  printf '$ curl -sS -X %s%s --cacert "$CA" --resolve %s:443:127.0.0.1 https://%s%s\n' "$2" "${shown}" "${host}" "${host}" "$(app_shown_path "$3")" >>"${EV}"
  private_file "${APP_B}"
  private_file "${APP_H}"
  AC_CODE="$(curl -sS -X "$2" "${args[@]}" --max-time 15 --cacert "${CA_FILE}" --resolve "${host}:443:127.0.0.1" \
    -D "${APP_H}" -o "${APP_B}" -w '%{http_code}' "https://${host}$3" 2>/dev/null)" || AC_CODE=curl-error
  AC_SVC="$(answer_src "${APP_H}")"
  [[ "${AC_CODE}" =~ ^2 && -z "${AC_SVC}" ]] && APP_HDR_MISSING+="$2 $(app_shown_path "$3") "
  return 0
}
app_quiet() { local EV=/dev/null; app_call "$@"; }   # app_call, not recorded (polls)

# app_expect <AC> <what> <code> <service> [jq test of the answer [jq args ...]]: records the answer (app_show) and
# the verdict: the code, the X-Nexus-Service header and the test.
app_expect() {
  local ok=0 ac="$1" what="$2" code="$3" svc="$4"
  shift 4
  note "  -> ${AC_CODE} x-nexus-service=${AC_SVC:--} $(app_show "${APP_B}")"
  [[ "${AC_CODE}" == "${code}" && "${AC_SVC}" == "${svc}" ]] || ok=1
  if [[ "${ok}" -eq 0 && $# -gt 0 ]]; then jq -e "${@:2}" "$1" "${APP_B}" >/dev/null 2>&1 || ok=1; fi
  check "${ac}" "${what}: ${code} from ${svc}" "${ok}" "got ${AC_CODE} from ${AC_SVC:--} $(app_show "${APP_B}")"
}

# app_body <file> <jq program> [jq args ...]: a private JSON request body.
app_body() { local f="$1"; shift; private_file "${f}" && jq -cn "$@" >"${f}"; }

# app_setup_token <tenant>: waits for status.invitationSent, then reads the setup link of the newest Mailpit message
# to the admin that links to the tenant's host. The token goes to a private file (M8_TOK) and into M8_VALUES.
app_setup_token() {
  local t="$1" host="$1.${ROOT_DOMAIN}" id f="${TMP}/app-msg-$1.json" link
  wait_until "${BOOTSTRAP_TIMEOUT}" "${t}: status.invitationSent" tenant_is "${t}" '.status.invitationSent==true' || return 1
  printf '$ %s\n' "curl -s 'http://127.0.0.1:<port-forward>/api/v1/search?query=to:\"<admin of ${t}>\"', then each message until one links to https://${host}${SETUP_PATH}   # nothing shown" >>"${EV}"
  for id in $(mail_ids "$(m8_email "${t}")"); do
    private_file "${f}"
    mail_msg "${id}" "${f}" || continue
    link="$(jq -r '.Text // ""' "${f}" | link_from_text "${host}" "${SETUP_PATH}")"
    rm -f "${f}"
    [[ -n "${link}" ]] || continue
    M8_TOK[$t]="${TMP}/app-tok-${t}"
    private_file "${M8_TOK[$t]}"
    token_from_link "${link}" | tr -d '\n' >"${M8_TOK[$t]}"
    m8_remember token "$(cat "${M8_TOK[$t]}")"
    note "  message ${id}: one setup link to https://${host}${SETUP_PATH}; its token is in a private file"
    return 0
  done
  return 1
}

# app_sign_in <tenant>: the admin's setup (the link's token and a run-generated password), then POST /login. The JWT
# goes to APP_JWT[tenant] and the bearer header line to APP_AUTH_H[tenant], both private and registered.
app_sign_in() {
  local t="$1" pw="${TMP}/app-pw-$1" login="${TMP}/app-login-$1.json" claims
  note "## AC 33: ${t}'s admin signs in"
  app_setup_token "${t}"
  check "AC 33" "${t}: the welcome email's setup link to https://${t}.${ROOT_DOMAIN}${SETUP_PATH} is in Mailpit" $? || return 1
  m8_password "${pw}"
  setup_post "${t}" "${M8_TOK[${t}]}" "${pw}"
  [[ "${SP_CODE}" == 200 && "${SP_BODY}" == '{"state":"active"}' ]]
  check "AC 33" "${t}: POST ${SETUP_PATH} with the link's token and a run-generated password: 200 {\"state\":\"active\"}" $? "${SP_CODE} ${SP_BODY}" || return 1
  app_body "${login}" --arg e "$(m8_email "${t}")" --rawfile p "${pw}" '{email:$e,password:$p}'
  app_call "${t}" POST /login "${login}" none
  if [[ "${AC_CODE}" == 503 ]]; then note "  503 (the bcrypt concurrency cap): one retry in 2s"; sleep 2; app_call "${t}" POST /login "${login}" none; fi
  rm -f "${login}"
  app_expect "AC 33" "${t}: POST /login with the admin's email and password (the JWT stays in a private file)" 200 auth \
    '.tokenType=="Bearer" and (.token|type)=="string" and (.expiresAt|type)=="string"' || { private_file "${APP_B}"; return 1; }
  APP_JWT[$t]="${TMP}/app-jwt-${t}" APP_AUTH_H[$t]="${TMP}/app-auth-${t}.h"
  private_file "${APP_JWT[$t]}"
  private_file "${APP_AUTH_H[$t]}"
  jq -j .token "${APP_B}" >"${APP_JWT[$t]}"
  private_file "${APP_B}"
  m8_remember jwt "$(cat "${APP_JWT[$t]}")"
  printf 'Authorization: Bearer %s\n' "$(cat "${APP_JWT[$t]}")" >"${APP_AUTH_H[$t]}"
  claims="$(app_claims <"${APP_JWT[$t]}")"
  note "  claim keys: $(jq -r 'keys|join(", ")' <<<"${claims}" 2>/dev/null)"
  jq -e --arg t "${t}" "${JQ_APP_CLAIMS}" <<<"${claims}" >/dev/null 2>&1
  check "AC 33" "${t}: the JWT's claims are iss nexus-auth, aud nexus, tenant ${t}, a sub and an expiry, and no email or name" $?
}

# app_ws_start <tenant> <frames file>: a websocket client (curl wss, the JWT from the private header file) in the
# background, for at most 120s; its PID goes in APP_WS_PIDS. Its response headers go to <frames file>.h.
app_ws_start() {
  local host="$1.${ROOT_DOMAIN}"
  printf '$ curl -sN --http1.1 -H @<%s'"'"'s bearer header> -D %s --cacert "$CA" --resolve %s:443:127.0.0.1 wss://%s/ws > %s &\n' \
    "$1" "$(basename "$2").h" "${host}" "${host}" "$(basename "$2")" >>"${EV}"
  private_file "$2"
  : >"$2.h"
  curl -sN --http1.1 --max-time 120 -H "@${APP_AUTH_H[$1]}" -D "$2.h" --cacert "${CA_FILE}" --resolve "${host}:443:127.0.0.1" \
    "wss://${host}/ws" >"$2" 2>/dev/null &
  APP_WS_PIDS+=("$!")
}
app_ws_up() { local f; for f in "$@"; do grep -qE '^HTTP/1\.1 101' "${f}.h" 2>/dev/null || return 1; done; }   # every client upgraded
# app_rt_pods_up <"pod value" lines> <Ready pods, space-separated>: how many of the Ready pods report a value >= 1.
app_rt_pods_up() { awk -v p=" $2 " '$2 >= 1 && index(p, " " $1 " ") { c++ } END { print c + 0 }' <<<"$1"; }
app_ws_stop() { local p; for p in "${APP_WS_PIDS[@]}"; do stop_bg "${p}"; done; APP_WS_PIDS=(); }

# app_post_ws <AC> <tenant> <channel id> <body file> <frames file ...>: POST /messages, then every client must get
# the message.created frame within APP_WS_SECONDS. Sets APP_MID to the new message's id.
APP_MID=""
app_post_ws() {
  local ac="$1" t="$2" cid="$3" body="$4" t0 res rc
  shift 4
  wait_until 15 "every websocket client of ${t} upgraded (101)" app_ws_up "$@"
  check "${ac}" "${t}: $# websocket client(s) on wss://${t}.${ROOT_DOMAIN}/ws with the JWT: 101 Switching Protocols" $? || return 1
  t0="$(app_now_ms)"
  app_call "${t}" POST /messages "${body}"
  app_expect "AC 33" "${t}: POST /messages to channel ${cid}" 201 messaging '.channelId==$c and (.id|type)=="string" and .text==$x' \
    --arg c "${cid}" --rawfile x "${body}.text" || return 1
  APP_MID="$(jq -r .id "${APP_B}")"
  note "  message id ${APP_MID}"
  printf '$ %s\n' "app_ws_wait <POST time> ${APP_MID} <frames files>   # ms from the POST to the frame, per client" >>"${EV}"
  res="$(app_ws_wait "${t0}" "${APP_MID}" "$@")"
  rc=$?
  note "  ${res}"
  check "${ac}" "${t}: every client got the message.created frame for ${APP_MID} within ${APP_WS_SECONDS}s of the POST" "${rc}" "${res}"
}

# app_msg_body <file> <channel id> <text>: the POST /messages body, private; the text also in <file>.text.
app_msg_body() {
  private_file "$1.text"
  printf '%s' "$3" >"$1.text"
  app_body "$1" --arg c "$2" --rawfile x "$1.text" '{channelId:$c,text:$x}'
}

# app_rows <tenant> <SQL>: one psql answer from the tenant's CNPG primary, database APP_MSG_DB (ids and counts only).
app_rows() {
  local pod
  pod="$(pg_primary "$1")"
  [[ -n "${pod}" ]] || { echo no-primary; return 1; }
  printf '%s\n' "$2" | k -n "tenant-$1" exec -i "${pod}" -c postgres -- psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1 -d "${APP_MSG_DB}" 2>&1 | tr '\n' ' ' | sed 's/ *$//'
}
app_rows_rec() { # <tenant> <SQL>: app_rows, recorded
  printf '$ %s\n' "printf '%s' \"$2\" | k -n tenant-$1 exec -i \$(primary) -c postgres -- psql -X -tA -F' ' -d ${APP_MSG_DB}" >>"${EV}"
  APP_ROWS="$(app_rows "$1" "$2")"
  note "  ${APP_ROWS}"
}

# app_rows_split <romeo's "ours theirs total"> <tango's>: romeo holds its message and not tango's, tango the reverse.
app_rows_split() {
  local ro rt rn go gt gn
  read -r ro rt rn <<<"$1"
  read -r go gt gn <<<"$2"
  [[ "${ro}" == 1 && "${rt}" == 0 && "${go}" == 0 && "${gt}" == 1 && "${rn}" =~ ^[0-9]+$ && "${gn}" =~ ^[0-9]+$ ]]
}

app_history_has() { app_quiet "$1" GET "/channels/$2/messages" && [[ "${AC_CODE}" == 200 ]] && jq -e --arg id "$3" '.messages|any(.id==$id)' "${APP_B}" >/dev/null 2>&1; }

app_ensure_tango() {
  if ! k get tenant "${SR_TANGO}" >/dev/null 2>&1; then
    note "## s3 did not run: we create ${SR_TANGO} (subscription) here"
    sr_create "setup" "${SR_TANGO}" subscription '{}' || return 1
  fi
  wait_until "${READY_TIMEOUT}" "Tenant ${SR_TANGO} Ready" tenant_ready "${SR_TANGO}" || return 1
  wait_until "${SR_WAIT}" "Tenant ${SR_TANGO} with ${SR_BP}" sr_has_search "${SR_TANGO}" || return 1
  # shellcheck disable=SC2016
  wait_until 180 "2 Ready ${APP_RT_BP} pods in tenant-${SR_TANGO}" bash -c '[[ "$(kubectl --context "$0" -n "$1" get pods -l "$2" -o json | jq "[$3]|length")" -ge 2 ]]' \
    "${CONTEXT}" "tenant-${SR_TANGO}" "app.kubernetes.io/name=${APP_RT_BP}" "${JQ_READY_PODS}"
}

# app_save_logs <tenant> <tag>: every container log, since s7 began, of each APP_SERVICES pod in tenant-<t>, into
# M8_LOGS (private). We save messaging's before its restart too: the old pod's log goes with it.
app_save_logs() {
  local s p
  for s in "${APP_SERVICES[@]}"; do
    for p in $(k -n "tenant-$1" get pods -l "app.kubernetes.io/name=${s}" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
      k -n "tenant-$1" logs "${p}" --all-containers --since-time="${APP_T0}" >"${M8_LOGS}/app-$1-$2-${p}.log" 2>&1
    done
  done
}

# app_save_spans <tenant>: the raw Tempo traces of the tenant since s7 began (at most 200), into M8_LOGS. Prints the count.
app_save_spans() {
  local q ids id n=0 start
  start="$(epoch "${APP_T0}")"
  q="$(jq -rn --arg q "{ resource.tenant = \"$1\" }" '$q|@uri')"
  printf '$ %s\n' "tempo 'api/search?q={ resource.tenant = \"$1\" }&limit=200&start=<s7 start>&end=<now>' then each api/traces/<id> into a private file" >>"${EV}"
  ids="$(tempo "api/search?q=${q}&limit=200&start=${start}&end=$(($(date +%s) + 60))" 2>/dev/null | jq -r '.traces[]?.traceID' | sort -u)"
  for id in ${ids}; do
    tempo "api/traces/${id}" >"${M8_LOGS}/app-span-$1-${id}.json" 2>/dev/null && n=$((n + 1))
  done
  echo "${n}"
}

# ---------------------------------------------------------------------------------------------------
# s7: the app (A.5): sign-in on romeo and tango, channels, messages, the websocket, persistence, video, search
# (74-app-flow.txt), isolation and refused tokens (75-app-isolation.txt), the routing header (76-routing-header.txt)
# and the leak scan (79-app-hygiene.txt).
sr_app() {
  sr_ev_open 74-app-flow.txt "The app on ${SR_ROMEO} and ${SR_TANGO}: sign-in, channels, messages, websocket, persistence, video, search (AC 33, 34, 36, 37, 38)"
  local r="${SR_ROMEO}" g="${SR_TANGO}" t text gtext cid gcid mid gmid rid name i f frames=() res pods n
  APP_T0="$(date -u +%FT%TZ)" APP_HDR_MISSING=""
  sr_ensure_registered
  check "setup" "${r} has ${SR_BP}" $? || return 0
  app_ensure_tango
  check "setup" "${g} (subscription) is Ready with 2 ${APP_RT_BP} pods" $? || { sr_not_ready_report "${g}"; return 0; }
  APP_NONCE="$(app_nonce)"
  text="e2e message ${M8_RUN_ID} ${APP_NONCE}" gtext="e2e message ${M8_RUN_ID} for ${g} only"
  m8_remember query "${APP_NONCE}" && m8_remember text "${text}" && m8_remember text "${gtext}"
  note "our message texts and search word are run-generated and registered for AC 43; we never record them"

  # Started here, in this shell: mailpit_api would otherwise start it inside a $(mail_search ...) subshell, where its
  # PID never reaches mailpit_pf_stop and the port-forward outlives the run.
  mailpit_pf_start
  check "setup" "a port-forward to ${MAIL_NS}/${MAIL_SVC} for the setup links" $? || return 0
  for t in "${r}" "${g}"; do app_sign_in "${t}" || { mailpit_pf_stop; return 0; }; done
  mailpit_pf_stop

  note "## AC 33: channels on ${r} with the JWT"
  name="e2e-${M8_RUN_ID}"
  app_body "${TMP}/app-channel.json" --arg n "${name}" '{name:$n}'
  app_call "${r}" POST /channels "${TMP}/app-channel.json"
  app_expect "AC 33" "POST /channels {\"name\":\"${name}\"}" 201 workspace '.name==$n and (.id|type)=="string"' --arg n "${name}" || return 0
  cid="$(jq -r .id "${APP_B}")"
  note "  channel id ${cid}"
  app_call "${r}" POST /channels "${TMP}/app-channel.json"
  app_expect "AC 33" "the same channel name again" 409 workspace '.error=="name_taken"'
  app_call "${r}" GET /channels
  app_expect "AC 33" "GET /channels lists ${cid}" 200 workspace '.channels|any(.id==$id)' --arg id "${cid}"
  app_body "${TMP}/app-empty.json" '{}'
  app_call "${r}" POST "/channels/${cid}/members" "${TMP}/app-empty.json"
  app_expect "AC 33" "POST /channels/${cid}/members for the caller, already a member as the creator" 200 workspace '.channelId==$c and (.userId|type)=="string"' --arg c "${cid}"
  app_call "${r}" GET "/members?channelId=${cid}"
  app_expect "AC 33" "GET /members?channelId=${cid} lists the admin" 200 workspace '.members|length>=1'

  note "## AC 36: a websocket client on ${r}, then a message"
  app_call "${r}" GET /ws
  app_expect "AC 36" "GET /ws with the JWT and no upgrade" 426 realtime-gateway '.error=="upgrade_required"'
  app_ws_start "${r}" "${TMP}/app-ws-${r}-1"
  app_msg_body "${TMP}/app-msg-${r}.json" "${cid}" "${text}"
  app_post_ws "AC 36" "${r}" "${cid}" "${TMP}/app-msg-${r}.json" "${TMP}/app-ws-${r}-1"
  mid="${APP_MID}"
  app_ws_stop
  [[ -n "${mid}" ]] || return 0
  app_call "${r}" GET "/channels/${cid}/messages?limit=50"
  app_expect "AC 33" "GET /channels/${cid}/messages holds ${mid}, newest first" 200 messaging '.messages[0].id==$id and .messages[0].text==$x' \
    --arg id "${mid}" --rawfile x "${TMP}/app-msg-${r}.json.text"

  note "## AC 34: persistence across a restart of messaging"
  app_save_logs "${r}" before-restart
  cmd "k -n tenant-${r} rollout restart deploy/messaging"
  cmd "k -n tenant-${r} rollout status deploy/messaging --timeout=300s"
  wait_until 90 "${r}: GET /channels/${cid}/messages holds ${mid} again" app_history_has "${r}" "${cid}" "${mid}"
  app_call "${r}" GET "/channels/${cid}/messages"
  app_expect "AC 34" "after kubectl rollout restart deploy/messaging, GET /channels/${cid}/messages still holds ${mid}" 200 messaging \
    '.messages|any(.id==$id)' --arg id "${mid}"
  app_rows_rec "${r}" "SELECT count(*) FROM messages WHERE id = '${mid}' AND channel_id = '${cid}';"
  [[ "${APP_ROWS}" == 1 ]]
  check "AC 34" "tenant-${r}'s CNPG database ${APP_MSG_DB} holds the row of ${mid}" $? "${APP_ROWS}"

  note "## AC 36: ${APP_WS_CLIENTS} to ${APP_WS_MAX_CLIENTS} websocket clients on ${g}'s ${APP_RT_BP} replicas"
  app_body "${TMP}/app-channel-${g}.json" --arg n "${name}" '{name:$n}'
  app_call "${g}" POST /channels "${TMP}/app-channel-${g}.json"
  app_expect "AC 35" "the same channel name on ${g} is ${g}'s own" 201 workspace '.name==$n' --arg n "${name}" || return 0
  gcid="$(jq -r .id "${APP_B}")"
  note "  channel id ${gcid}"
  # LeastRequest may put back-to-back clients on one replica, so we open them one at a time, each to its 101, and
  # open more (up to APP_WS_MAX_CLIENTS) until both Ready replicas report a connection. Only then do we POST.
  pods="$(k -n "tenant-${g}" get pods -l "app.kubernetes.io/name=${APP_RT_BP}" -o json | jq -r "${JQ_READY_PODS}" | sort | tr '\n' ' ')"
  n=0 i=0
  while :; do
    if ((i >= APP_WS_CLIENTS)); then
      scrape_now "tenant-${g}"
      printf '$ %s\n' "promq '${APP_RT_METRIC}{namespace=\"tenant-${g}\"}' | jq -r '.data.result[]|\"\\(.metric.pod) \\(.value[1])\"'" >>"${EV}"
      res="$(promq "${APP_RT_METRIC}{namespace=\"tenant-${g}\"}" 2>/dev/null | jq -r '.data.result[]|"\(.metric.pod) \(.value[1])"' 2>/dev/null | sort)"
      note "${res:-  none}"
      n="$(app_rt_pods_up "${res}" "${pods% }")"
      ((n >= 2 || i >= APP_WS_MAX_CLIENTS)) && break
    fi
    i=$((i + 1))
    frames+=("${TMP}/app-ws-${g}-${i}")
    app_ws_start "${g}" "${frames[-1]}"
    wait_until 15 "websocket client ${i} of ${g} upgraded (101)" app_ws_up "${frames[-1]}"
  done
  [[ "${n}" -ge 2 ]]
  check "AC 36" "both Ready ${APP_RT_BP} pods of ${g} (${pods% }) report ${APP_RT_METRIC} >= 1 with ${i} client(s) open" $? "${n} pod(s)"
  app_msg_body "${TMP}/app-msg-${g}.json" "${gcid}" "${gtext}"
  app_post_ws "AC 36" "${g}" "${gcid}" "${TMP}/app-msg-${g}.json" "${frames[@]}"
  gmid="${APP_MID}"
  app_ws_stop

  note "## AC 37: video on ${r} (maxParticipants ${APP_MAX_PARTICIPANTS})"
  app_body "${TMP}/app-room.json" '{name:"e2e-room"}'
  app_call "${r}" POST /rooms "${TMP}/app-room.json"
  app_expect "AC 37" "POST /rooms" 201 video-calls '.maxParticipants==$m and .participants==0 and (.id|type)=="string"' --argjson m "${APP_MAX_PARTICIPANTS}" || rid=""
  rid="$(jq -r '.id // empty' "${APP_B}")"
  note "  room id ${rid:-none}"
  if [[ -n "${rid}" ]]; then
    app_call "${r}" GET "/rooms/${rid}"
    app_expect "AC 37" "GET /rooms/${rid}" 200 video-calls '.id==$id' --arg id "${rid}"
    for i in $(seq "${APP_MAX_PARTICIPANTS}"); do
      app_call "${r}" POST "/rooms/${rid}/join" "${TMP}/app-empty.json"
      app_expect "AC 37" "join ${i} of ${APP_MAX_PARTICIPANTS}" 201 video-calls '.roomId==$id and .participants==$n' --arg id "${rid}" --argjson n "${i}"
    done
    app_call "${r}" POST "/rooms/${rid}/join" "${TMP}/app-empty.json"
    app_expect "AC 37" "one join more than maxParticipants" 409 video-calls '.error=="room_full"'
  fi
  app_call "${r}" GET "/rooms/$(cat /proc/sys/kernel/random/uuid)"
  app_expect "AC 37" "GET /rooms/<a random id>" 404 video-calls '.error=="room_not_found"'

  note "## AC 38: search on ${r}"
  app_call "${r}" GET "/search?q=${APP_NONCE}"
  app_expect "AC 38" "GET /search?q=<our word> finds ${mid}" 200 search '.results|any(.id==$id)' --arg id "${mid}"
  app_call "${r}" GET /search
  app_expect "AC 38" "GET /search without q" 400 search '.error=="invalid_request"'
  app_call "${r}" GET "/search?q=%20"
  app_expect "AC 38" "GET /search with a blank q" 400 search '.error=="invalid_request"'

  sr_app_isolation "${cid}" "${mid}" "${gcid}" "${gmid}" "${rid}"
  sr_app_routing
  sr_app_hygiene
}

# 75: isolation between romeo and tango, and the tokens every service refuses (AC 33, 35, 38).
sr_app_isolation() {
  local cid="$1" mid="$2" gcid="$3" gmid="$4" rid="$5" r="${SR_ROMEO}" g="${SR_TANGO}" kind hf c m p s bad paths=()
  sr_ev_open 75-app-isolation.txt "Isolation between ${SR_ROMEO} and ${SR_TANGO}, and refused tokens (AC 33, 35, 38)"
  note "## AC 35: each tenant's JWT on the other tenant"
  app_call "${g}" GET /channels "" "${r}"
  app_expect "AC 35" "${r}'s JWT on ${g}: GET /channels" 401 workspace '.error=="unauthorized"'
  grep -qi '^www-authenticate: *bearer' "${APP_H}"
  check "AC 33" "the 401 carries WWW-Authenticate: Bearer" $?
  app_call "${r}" GET /channels "" "${g}"
  app_expect "AC 35" "${g}'s JWT on ${r}: GET /channels" 401 workspace
  app_call "${g}" GET "/search?q=${APP_NONCE}"
  app_expect "AC 38" "${g}'s search for ${r}'s word finds nothing" 200 search '.results|length==0'
  app_call "${g}" GET "/channels/${cid}/messages"
  note "  ${r}'s channel on ${g}: ${AC_CODE} from ${AC_SVC:--}"
  [[ "${AC_CODE}" =~ ^(200|404)$ && "${AC_SVC}" == messaging ]] && ! jq -e --arg id "${mid}" '.messages|any(.id==$id)' "${APP_B}" >/dev/null 2>&1
  check "AC 35" "${g}'s history for ${r}'s channel id does not show ${mid} (200 or 404 from messaging)" $?
  app_call "${g}" GET /channels
  app_expect "AC 35" "${g}'s channels do not include ${r}'s ${cid}" 200 workspace '(.channels|any(.id==$id))|not' --arg id "${cid}"
  note "## AC 35: rows per tenant (CNPG database ${APP_MSG_DB}; ids and counts only)"
  app_rows_rec "${r}" "SELECT count(*) FILTER (WHERE id = '${mid}'), count(*) FILTER (WHERE id = '${gmid:-00000000-0000-0000-0000-000000000000}'), count(*) FROM messages;"
  local rr="${APP_ROWS}"
  app_rows_rec "${g}" "SELECT count(*) FILTER (WHERE id = '${mid}'), count(*) FILTER (WHERE id = '${gmid:-00000000-0000-0000-0000-000000000000}'), count(*) FROM messages;"
  app_rows_split "${rr}" "${APP_ROWS}"
  check "AC 35" "${r}'s database holds ${mid} and not ${g}'s message; ${g}'s holds its own and not ${mid}" $? "${r}: ${rr}; ${g}: ${APP_ROWS}"

  note "## AC 33: tokens every protected route refuses with 401 (no token, a bad signature, alg none, another tenant's); an expired token is the unit vectors' case (73)"
  private_file "${TMP}/app-forged"
  for kind in none badsig; do
    app_forge "${kind}" <"${APP_JWT[${r}]}" >"${TMP}/app-forged" || { check "AC 33" "forge a ${kind} token" 1; continue; }
    m8_remember jwt "$(tr -d '\n' <"${TMP}/app-forged")"
    private_file "${TMP}/app-auth-${kind}.h"
    printf 'Authorization: Bearer %s\n' "$(tr -d '\n' <"${TMP}/app-forged")" >"${TMP}/app-auth-${kind}.h"
  done
  rm -f "${TMP}/app-forged"
  paths=("GET /channels workspace" "GET /channels/${cid}/messages messaging" "GET /search?q=x search" "GET /ws ${APP_RT_BP}")
  [[ -n "${rid}" ]] && paths+=("GET /rooms/${rid} video-calls")
  for kind in none-token "alg-none:${TMP}/app-auth-none.h" "bad-signature:${TMP}/app-auth-badsig.h" "${g}-token:${g}"; do
    bad=""
    for c in "${paths[@]}"; do
      read -r m p s <<<"${c}"
      case "${kind}" in none-token) hf=none ;; *) hf="${kind#*:}" ;; esac
      app_call "${r}" "${m}" "${p}" "" "${hf}"
      [[ "${AC_CODE}/${AC_SVC}" == "401/${s}" ]] || bad+="${m} ${p} -> ${AC_CODE}/${AC_SVC:--}; "
    done
    note "  ${kind%%:*}: ${bad:-every path 401 from its service}"
    [[ -z "${bad}" ]]
    check "AC 33" "${r}: ${kind%%:*} gets 401 from workspace, messaging, search, ${APP_RT_BP}$([[ -n ${rid} ]] && echo ' and video-calls')" $? "${bad}"
  done
}

# 76: every answer names its service in X-Nexus-Service through Envoy; Envoy's own answers do not (AC 32).
sr_app_routing() {
  local c m p s a bad="" r="${SR_ROMEO}"
  sr_ev_open 76-routing-header.txt "The routing proof: X-Nexus-Service on every service answer through Envoy, never on Envoy's own (AC 32)"
  printf '$ %s\n' "for each ROUTE_CASES, VIDEO_CASES and search case: gw_answer ${r} <method> <path>   # code/x-nexus-service" >>"${EV}"
  for c in "${ROUTE_CASES[@]}" "${VIDEO_CASES[@]}" "GET ${SR_PATH}?q=hello ${SR_BP}"; do
    read -r m p s <<<"${c}"
    a="$(gw_answer "${r}" "${m}" "${p}")"
    note "  ${m} ${p} -> ${a}"
    [[ "${a}" == "$(route_want "${m}" "${p}" "${s}")" ]] || bad+="${m} ${p} "
  done
  [[ -z "${bad}" ]]
  check "AC 32" "every anonymous routed case on ${r} answers route_want's code with X-Nexus-Service naming its service" $? "${bad}"
  note "  authenticated answers without the header in 74 and 75: ${APP_HDR_MISSING:-none}"
  [[ -z "${APP_HDR_MISSING}" ]]
  check "AC 32" "every 2xx answer s7 got through Envoy carried X-Nexus-Service" $? "${APP_HDR_MISSING}"
  for p in /nope "${SR_PATH}/"; do
    gw "${r}" GET "${p}"
    [[ "${GW_CODE}" == 404 && "${GW_UPSTREAM}" == no && -z "${GW_SVC}" ]]
    check "AC 32" "GET ${p}: Envoy's own 404, without X-Nexus-Service" $? "got ${GW_CODE} upstream=${GW_UPSTREAM} service=${GW_SVC:--}"
  done
}

# app_e2e_evidence <evidence file name>: one the e2e wrote. 70 to 73, 77 and 78 are the services' unit, contract and
# vector runs (73 holds test JWTs on purpose), and 79 is this scan's own report.
app_e2e_evidence() { [[ -n "$1" && ! "$1" =~ ^(7[0-3]|7[7-9])- ]]; }

# 79: no JWT, password, setup token, message text or search word in the services' logs and spans, or in any evidence
# file (AC 43).
sr_app_hygiene() {
  local t files=() f hits ns=0 nl=0 n
  sr_ev_open 79-app-hygiene.txt "No JWT, password, setup token, message text or search word in service logs, spans or e2e evidence (AC 43)"
  app_ws_stop
  for t in "${SR_ROMEO}" "${SR_TANGO}"; do
    app_save_logs "${t}" end
    n="$(app_save_spans "${t}")"
    ns=$((ns + n))
  done
  for f in "${M8_LOGS}"/app-*.log "${M8_LOGS}"/app-span-*.json; do [[ -f "${f}" ]] && files+=("${f}"); done
  nl="$(ls "${M8_LOGS}"/app-*.log 2>/dev/null | wc -l)"
  while IFS= read -r f; do app_e2e_evidence "${f}" && files+=("${EVIDENCE_DIR}/${f}"); done < <(cd "${EVIDENCE_DIR}" && evidence_files)
  note "  ${nl} service log files (${APP_SERVICES[*]}, both tenants, since ${APP_T0}), ${ns} Tempo traces, $((${#files[@]} - nl - ns)) evidence files"
  printf '$ %s\n' "app_hygiene_scan <those files>   # leak_scan (registered tokens, passwords, JWTs, texts, search word), secret_scan, 'Bearer ey' and JWT shapes; file:line only" >>"${EV}"
  hits="$(app_hygiene_scan "${files[@]}" | sed -e "s#^${M8_LOGS}/##" -e "s#^${EVIDENCE_DIR}/##")"
  note "  ${hits:-none}"
  [[ "${nl}" -gt 0 && -z "${hits}" ]]
  check "AC 43" "no JWT, password, setup token, message text or search word in the service logs, spans or evidence" $? "${hits//$'\n'/; }"
  [[ "${ns}" -gt 0 ]]
  check "AC 43" "the scan covered Tempo spans of both tenants since s7 began (${ns} traces)" $?
}

# s9: teardown; the operators kept their pods; the leak scan (AC 17, 22).
sr_teardown() {
  sr_ev_open 47-search-teardown.txt "Teardown: our Tenants and the blueprint gone, the operators' pods unchanged, no admin value or secret in logs, events or status (AC 17, 22)"
  local f hits shits files=() d ops
  for f in "${SR_TL_FILES[@]}"; do fin_tl_stop "${f}"; done
  mkdir -p "${M8_LOGS}" && chmod 700 "${M8_LOGS}"
  k get tenants -l "${SR_LABEL}=true" -o json 2>/dev/null | jq -c '.items[]|{name:.metadata.name,status}' >"${M8_LOGS}/sr-status.json"
  sr_delete_ours
  check "setup" "every Tenant of this group and its namespace are gone" $?
  sr_unregister_wait
  check "setup" "the ${SR_BP} blueprint is gone and no ${SR_KIND} exists anywhere: the catalog is back to the default eight" $?
  cmd "k get serviceblueprints --no-headers | wc -l"

  note "## AC 17: the operator pods, s0 against now"
  printf '$ %s\n' "k -n ${OP_NS} get pods -l <tenant operator>,<extended-namespace operator> -o json | jq '<name uid restarts>'" >>"${EV}"
  ops="$(sr_op_pods)"
  note "${ops}"
  [[ -n "${SR_OPS0}" && "${ops}" == "${SR_OPS0}" ]]
  check "AC 17" "the tenant and ExtendedNamespace operator pods kept their UIDs and restartCounts from s0 (no restart for a new kind)" $? \
    "$(diff <(echo "${SR_OPS0}") <(echo "${ops}") | tr '\n' ' ')"

  note "## AC 22: the leak scan over the operator log, our Tenants' events and status, the timeline, the collector's logs and our evidence"
  save_operator_log
  cp "${OPLOG}" "${M8_LOGS}/sr-operator-saved.log" 2>/dev/null
  k -n "${OP_NS}" logs -l "${OP_SELECTOR}" --all-containers --since-time="${RUN_START_TS:-1970-01-01T00:00:00Z}" --tail=-1 >"${M8_LOGS}/sr-operator-now.log" 2>&1
  k -n "${OP_NS}" logs -l "${SR_ENS_SELECTOR}" --all-containers --since-time="${RUN_START_TS:-1970-01-01T00:00:00Z}" --tail=-1 >"${M8_LOGS}/sr-ens-operator.log" 2>&1
  k -n "${NEXUS_OPERATORS_NS}" logs "deploy/${SR_OPERATOR}" --since-time="${RUN_START_TS:-1970-01-01T00:00:00Z}" --tail=-1 >"${M8_LOGS}/sr-search-operator.log" 2>&1
  k get events -A -o json 2>/dev/null | jq -c --argjson n "$(printf '%s\n' "${SR_TENANTS[@]}" | jq -R . | jq -sc .)" \
    '.items[]|select((.involvedObject.kind=="Tenant" and (.involvedObject.name as $x|$n|index($x))) or ((.involvedObject.namespace // "") as $ns|$n|map("tenant-" + .)|index($ns)))|{ns:.involvedObject.namespace,name:.involvedObject.name,reason,type,message}' \
    >"${M8_LOGS}/sr-events.json"
  files=("${M8_LOGS}"/sr-*.log "${M8_LOGS}/sr-events.json" "${M8_LOGS}/sr-status.json")
  for f in "${SR_TL_FILES[@]}"; do [[ -f "${f}" ]] && files+=("${f}"); done
  d="$(fin_td_dir "${SR_ROMEO}")"
  for f in "${d}"/logs/*.log "${d}/collect.log"; do [[ -f "${f}" ]] && files+=("${f}"); done
  for f in "${SR_EV_FILES[@]}"; do [[ -f "${EVIDENCE_DIR}/${f}" && "${f}" != 47-* ]] && files+=("${EVIDENCE_DIR}/${f}"); done
  note "  $(grep -c . "${M8_LOGS}/sr-events.json") events of our Tenants and namespaces; ${#files[@]} files"
  printf '$ %s\n' "leak_scan <those files>; secret_scan <the same>   # file:line only" >>"${EV}"
  hits="$(leak_scan "${files[@]}" | sed -e "s#^${TMP}/##" -e "s#^${EVIDENCE_DIR}/##")"
  shits="$(secret_scan "${files[@]}" | sed -e "s#^${TMP}/##" -e "s#^${EVIDENCE_DIR}/##")"
  note "  registered values: ${hits:-none}"
  note "  secret-looking: ${shits:-none}"
  [[ -z "${hits}" && -z "${shits}" ]]
  check "AC 22" "no admin email or name, token or secret-looking content in the operator logs, events, status, timeline, collector logs or our evidence" $?
}

# m10_cleanup: from tenant-e2e.sh's EXIT trap, first of the group cleanups. It stops s7's websocket clients and our
# timeline sampler and, once the group ran, deletes the search blueprint and waits until no SearchService exists
# anywhere, so the catalog is back to the default eight whatever stopped the run.
m10_cleanup() {
  local f i o
  app_ws_stop
  mailpit_pf_stop
  for f in "${SR_TL_FILES[@]}"; do
    rm -f "${f}.on"
    stop_bg "${FIN_TL_PIDS[${f}]:-}"
    unset 'FIN_TL_PIDS[${f}]'
  done
  SR_TL_FILES=()
  [[ "${SEARCH_RAN}" -eq 1 ]] || return 0
  if k get serviceblueprint "${SR_BP}" >/dev/null 2>&1; then
    echo "==> deleting ServiceBlueprint ${SR_BP} (search group)" >&2
    k delete serviceblueprint "${SR_BP}" --ignore-not-found --wait=false >&2 || true
  fi
  for ((i = 0; i < SR_WAIT; i += 5)); do
    o="$(k get "${SR_RESOURCE}" -A -o name 2>/dev/null)" && [[ -z "${o}" ]] && return 0
    sleep 5
  done
  echo "==> ${SR_KIND} objects remain after ${SR_WAIT}s: ${o}" >&2
  return 0
}

# ---------------------------------------------------------------------------------------------------
# Self-tests (run inside tenant-e2e.sh's self_test: its t helper and counters; never name a local n or fails)

m10_self_test() {
  local saved_steps="${SR_STEPS}" fx="${ROOT}/hack/e2e/selftest" d="${TMP}/st10" doc tl o b a list
  mkdir -p "${d}"
  t "m10_select_steps: s2,s5" pass m10_select_steps s2,s5
  t "m10_select_steps: s2,s5 selects ' s2 s5 '" pass test "${SR_STEPS}" == " s2 s5 "
  t "m10_select_steps: a repeat is one" pass test "$(m10_select_steps s6,s6 && echo "${SR_STEPS}")" == " s6 "
  t "m10_select_steps: s0 is not selectable" fail m10_select_steps s0
  t "m10_select_steps: s9 is not selectable" fail m10_select_steps s1,s9
  t "m10_select_steps: s7 (the app) is a step" pass test "$(m10_select_steps s7 && echo "${SR_STEPS}")" == " s7 "
  t "m10_select_steps: s8 does not exist" fail m10_select_steps s8
  t "m10_select_steps: a finalizer step is not a search step" fail m10_select_steps f1
  t "m10_select_steps: nothing" fail m10_select_steps ""
  SR_STEPS=" s4 "
  t "sr_step_on: a selected step" pass sr_step_on s4
  t "sr_step_on: a step left out" fail sr_step_on s6
  SR_STEPS=""
  t "sr_step_on: every step when none was selected" pass sr_step_on s1
  SR_STEPS="${saved_steps}"

  doc="$(M8_RUN_ID=st sr_tenant_doc "${SR_SIERRA}" free '{"search":{"enabled":false}}')"
  t "sr_tenant_doc: our label, not the M8 one" pass jq -e --arg m "${M8_LABEL}" --arg h "${SR_LABEL}" '.metadata.labels[$h]=="true" and (.metadata.labels|has($m)|not)' <<<"${doc}"
  t "sr_tenant_doc: name, subdomain, plan and features" pass jq -e '.metadata.name=="sierra" and .spec.subdomain=="sierra" and .spec.plan=="free" and .spec.features.search.enabled==false' <<<"${doc}"
  t "sr_tenant_doc: an example.com admin with the group's name" pass jq -e '.spec.admin.firstName=="Caspian" and (.spec.admin.email|endswith("@example.com"))' <<<"${doc}"
  t "sr_tenant_doc: no finalizers" pass jq -e '.metadata|has("finalizers")|not' <<<"${doc}"

  list="${fx}/tenants-search.json"
  o="$(jq -r --argjson plans '["free","subscription"]' --argjson deps '["postgres"]' --arg bp search "${JQ_SR_ELIGIBLE}" "${list}" | tr '\n' ' ')"
  t "JQ_SR_ELIGIBLE: default free, subscription, opted in, no features at all" pass test "${o}" == "free-default sub-default opted-in no-features "
  t "JQ_SR_ELIGIBLE: enabled=false is out (jq's // would read it as missing)" fail grep -q 'opted-out' <<<"${o}"
  t "JQ_SR_ELIGIBLE: a plan the blueprint is not eligible on" pass test "$(jq -r --argjson plans '["subscription"]' --argjson deps '[]' --arg bp search "${JQ_SR_ELIGIBLE}" "${list}" | tr '\n' ' ')" == "sub-default "
  t "JQ_SR_ELIGIBLE: a disabled dependency is out" fail grep -q 'no-postgres' <<<"${o}"
  t "JQ_SR_ELIGIBLE: without the dependency rule, no-postgres is in" pass grep -q 'no-postgres' <(jq -r --argjson plans '["free","subscription"]' --argjson deps '[]' --arg bp search "${JQ_SR_ELIGIBLE}" "${list}")
  t "JQ_SR_ELIGIBLE: a Tenant being deleted is out" fail grep -q 'deleting' <<<"${o}"

  t "ac3_path_ok: a controller test" pass ac3_path_ok operators/tenant/internal/controller/tenant_controller_test.go
  t "ac3_path_ok: late CRD testdata" pass ac3_path_ok operators/tenant/internal/controller/testdata/late-crds/gadgets.yaml
  t "ac3_path_ok: the e2e group" pass ac3_path_ok hack/e2e/m10-groups.sh
  t "ac3_path_ok: a self-test fixture" pass ac3_path_ok hack/e2e/selftest/tenants-search.json
  t "ac3_path_ok: the coverage floors" pass ac3_path_ok hack/coverage-floors.txt
  t "ac3_path_ok: the walkthrough scripts" pass test "$(ac3_path_ok hack/walkthrough.sh && ac3_path_ok hack/record-walkthrough.sh && echo y)" == y
  t "ac3_path_ok: the write-up and the GIF" pass test "$(ac3_path_ok docs/tlm-platform/index.md && ac3_path_ok docs/walkthrough/tlm-walkthrough.gif && echo y)" == y
  t "ac3_path_ok: Makefile and README" pass test "$(ac3_path_ok Makefile && ac3_path_ok README.md && echo y)" == y
  t "ac3_path_ok: controller product code" fail ac3_path_ok operators/tenant/internal/controller/tenant_controller.go
  t "ac3_path_ok: a file named like testdata" fail ac3_path_ok operators/tenant/internal/controller/testdata_helper.go
  t "ac3_path_ok: the API" fail ac3_path_ok api/v1alpha1/tenant_types.go
  t "ac3_path_ok: config" fail ac3_path_ok config/tenant/rbac/role.yaml
  t "ac3_path_ok: deploy" fail ac3_path_ok deploy/samples/tenant-free.yaml
  t "ac3_path_ok: platform-up" fail ac3_path_ok hack/platform-up.sh
  t "ac3_path_ok: CLAUDE.md (approved amendment)" pass ac3_path_ok CLAUDE.md
  t "ac3_path_ok: the kind config (approved amendment)" pass ac3_path_ok deploy/kind/cluster.yaml
  t "ac3_path_ok: another kind file" fail ac3_path_ok deploy/kind/other.yaml
  t "ac3_path_ok: a nested README is not the README" fail ac3_path_ok operators/README.md

  b="$(printf '%s\n' 'authservices/auth rv=10' 'httproutes/auth rv=11' 'secrets/auth-jwt rv=12')"
  t "sr_changed: unchanged" pass test -z "$(sr_changed "${b}" "${b}")"
  t "sr_changed: a new object is not a change" pass test -z "$(sr_changed "${b}" "$(printf '%s\n' "${b}" 'searchservices/search rv=40')")"
  t "sr_changed: a changed resourceVersion" pass test "$(sr_changed "${b}" "$(sed 's/rv=11/rv=41/' <<<"${b}")")" == "httproutes/auth rv=11"
  t "sr_changed: an object gone" pass test "$(sr_changed "${b}" "$(grep -v jwt <<<"${b}")")" == "secrets/auth-jwt rv=12"
  a="$(printf '%s\n' "${b}" 'searchservices/search rv=40' 'httproutes/search rv=41' 'backendtlspolicies/search rv=42' 'secrets/search-tls rv=43' 'secrets/sh.helm.release.v1.search.v1 rv=44')"
  t "sr_changed with sr_own_re: search's own objects going is not a change" pass test -z "$(sr_changed "${a}" "${b}" "$(sr_own_re)")"
  t "sr_changed with sr_own_re: another object going still is" pass test "$(sr_changed "${a}" "$(grep -v auth-jwt <<<"${b}")" "$(sr_own_re)")" == "secrets/auth-jwt rv=12"
  t "sr_own_re: searchx is not search" fail grep -qE "$(sr_own_re)" <<<'httproutes/searchx rv=1'

  o="$(printf '%s\n' 'auth: Exact /login -> auth:8443' 'search: Exact /search -> search:8443' 'searchx: Exact /searchx -> searchx:8443')"
  t "sr_rule_lines: exactly the one search rule" pass test "$(sr_rule_lines "${o}")" == "${SR_RULE}"
  t "sr_rule_lines: a second rule shows" fail test "$(sr_rule_lines "$(printf '%s\n' "${o}" 'search: PathPrefix /search -> search:8443')")" == "${SR_RULE}"
  t "sr_rule_lines: a PathPrefix rule is not the Exact one" fail test "$(sr_rule_lines 'search: PathPrefix /search -> search:8443')" == "${SR_RULE}"
  t "sr_not_before: created after the dependency was Ready" pass sr_not_before 2026-12-16T10:00:00Z 2026-12-16T10:00:04Z
  t "sr_not_before: the same second" pass sr_not_before 2026-12-16T10:00:00Z 2026-12-16T10:00:00Z
  t "sr_not_before: created before" fail sr_not_before 2026-12-16T10:00:05Z 2026-12-16T10:00:04Z
  t "sr_not_before: the dependency never Ready" fail sr_not_before "" 2026-12-16T10:00:04Z

  o="$(quota_report <"${fx}/resourcequota.json")"
  t "quota_report: within hard" pass quota_report <"${fx}/resourcequota.json"
  t "quota_report: headroom in millicores" pass grep -qx 'tenant-quota limits.cpu used 3550m of 6 headroom 2450m ok' <<<"${o}"
  t "quota_report: headroom in Mi" pass grep -qx 'tenant-quota limits.memory used 3040Mi of 8Gi headroom 5152Mi ok' <<<"${o}"
  t "quota_report: pods" pass grep -qx 'tenant-quota pods used 20 of 30 headroom 10 ok' <<<"${o}"
  t "quota_report: used over hard" fail quota_report < <(jq '.items[0].status.used["limits.cpu"]="6100m"' "${fx}/resourcequota.json")
  t "quota_report: 6 cores is not over 6" pass quota_report < <(jq '.items[0].status.used["limits.cpu"]="6"' "${fx}/resourcequota.json")
  t "quota_report: no quota at all" fail quota_report <<<'{"items":[]}'

  printf '%s\n' '{"panels":[{"targets":[{"expr":"sum by (service) (rate(http_requests_total{tenant=\"$tenant\",service=~\"$service\",code=~\"5..\"}[$__rate_interval]))"}]},
    {"targets":[{"expr":"sum by (service) (rate(http_requests_total{tenant=\"$tenant\",service=~\"$service\"}[$__rate_interval]))"}]}]}' >"${d}/dash.json"
  t "sr_dash_query: the request-rate query, variables filled" pass test "$(sr_dash_query "${d}/dash.json" romeo)" == 'sum by (service) (rate(http_requests_total{tenant="romeo",service=~".*"}[5m]))'
  t "sr_dash_query: nothing without such a panel" pass test -z "$(sr_dash_query <(echo '{"panels":[]}') romeo)"

  printf '%s\n' 'PASS [AC 13] chart render' '# ---- m: x' 'PASS [AC 13] SearchService/search: helm cleared' 'FAIL [AC 13] RedisInstance/redis: x' \
    'PASS [AC 13] SearchService/searchx: y' >"${d}/td"
  t "td_object_verdict: PASS for the object after the marker" pass test "$(td_object_verdict "${d}/td" '# ---- m' SearchService/search)" == PASS
  t "td_object_verdict: FAIL for another" pass test "$(td_object_verdict "${d}/td" '# ---- m' RedisInstance/redis)" == FAIL
  t "td_object_verdict: none for an object not judged" pass test "$(td_object_verdict "${d}/td" '# ---- m' AuthService/auth)" == none
  printf '%s\n' '# ---- m: x' 'FAIL [AC 13] SearchService/search: stuck' '# ---- m: y' 'PASS [AC 13] AuthService/auth: ok' >"${d}/td2"
  t "td_object_verdict: only the last section counts" pass test "$(td_object_verdict "${d}/td2" '# ---- m' SearchService/search)" == none

  o="$(jq -r --arg ts T --arg dep PostgresServiceReady --arg sr SearchServiceReady "${JQ_SR_TL}" <<<'{"metadata":{"name":"romeo"},"spec":{"admin":{"email":"a@example.com"}},
    "status":{"phase":"Provisioning","conditions":[{"type":"TenantReady","status":"False"},{"type":"PostgresServiceReady","status":"True"},{"type":"SearchServiceReady","status":"False","reason":"NotReady"}]}}')"
  t "JQ_SR_TL: the line's fields" pass test "${o}" == "T tenant/romeo phase=Provisioning ready=False dep=True sr=False/NotReady"
  t "JQ_SR_TL: no spec value" fail grep -q example <<<"${o}"
  tl="${d}/tl"
  printf '%s\n' '2026-12-16T10:00:01Z tenant/romeo phase=Ready ready=True dep=True sr=-/- ens=no cert=absent cr=absent route=no btp=no' \
    '2026-12-16T10:00:03Z tenant/romeo phase=Provisioning ready=False dep=True sr=-/- ens=yes cert=False cr=absent route=no btp=no' \
    '2026-12-16T10:00:09Z tenant/romeo phase=Provisioning ready=False dep=True sr=False/NotReady ens=yes cert=True cr=2026-12-16T10:00:08Z route=no btp=no' \
    '2026-12-16T10:00:30Z tenant/romeo phase=Ready ready=True dep=True sr=True/Ready ens=yes cert=True cr=2026-12-16T10:00:08Z route=yes btp=yes' >"${tl}"
  t "timeline: the first ens=yes" pass test "$(tl_first_at "${tl}" tenant/romeo ' ens=yes')" == 2026-12-16T10:00:03Z
  t "timeline: the first cr" pass test "$(tl_first_at "${tl}" tenant/romeo ' cr=[0-9]')" == 2026-12-16T10:00:09Z
  t "timeline: the first sr=True" pass test "$(tl_first_at "${tl}" tenant/romeo ' sr=True')" == 2026-12-16T10:00:30Z
  t "timeline: never Degraded" pass tl_never "${tl}" tenant/romeo '^phase=Degraded '
  t "timeline: a Degraded sample" fail tl_never <(cat "${tl}"; echo 'T tenant/romeo phase=Degraded ready=False') tenant/romeo '^phase=Degraded '

  # m10_cleanup after an aborted run: the sampler is gone, the blueprint deleted, the wait ends once no SearchService
  # is listed. kubectl is a stub that logs what it was asked.
  local klog="${d}/k.log" pid wpid alive=0
  : >"${klog}"
  kubectl() { echo "$*" >>"${klog}"; return 0; }
  sleep 30 & pid=$!
  sleep 30 & wpid=$!
  APP_WS_PIDS=("${wpid}")
  FIN_TL_PIDS[${d}/tl-a]="${pid}" SR_TL_FILES=("${d}/tl-a")
  touch "${d}/tl-a.on"
  SEARCH_RAN=1
  m10_cleanup 2>/dev/null
  kill -0 "${pid}" 2>/dev/null && alive=1
  t "m10_cleanup: the timeline sampler is gone" pass test "${alive}" -eq 0
  t "m10_cleanup: s7's websocket clients are gone" fail kill -0 "${wpid}"
  t "m10_cleanup: no websocket client left to stop" pass test "${#APP_WS_PIDS[@]}" -eq 0
  t "m10_cleanup: its on-file is removed" fail test -e "${d}/tl-a.on"
  t "m10_cleanup: the blueprint is deleted" pass grep -q "delete serviceblueprint ${SR_BP} --ignore-not-found --wait=false" "${klog}"
  t "m10_cleanup: it lists ${SR_KIND} objects in every namespace" pass grep -q "get ${SR_RESOURCE} -A -o name" "${klog}"
  t "m10_cleanup: state reset" pass test "${#SR_TL_FILES[@]}" -eq 0
  : >"${klog}"
  SEARCH_RAN=0
  m10_cleanup 2>/dev/null
  unset -f kubectl
  t "m10_cleanup when the group did not run touches nothing" fail grep -q . "${klog}"

  # s7's pure helpers (A.5). A test JWT made here (an HS256 header, our claims, a made-up signature): no secret.
  local jh jp jwt f1 f2 saved_values="${M8_VALUES}" ev="${d}/ev74" o2
  t "app_nonce: 12 lowercase letters" pass grep -qxE '[a-z]{12}' <<<"$(app_nonce)"
  t "app_nonce: two differ" fail test "$(app_nonce)" == "$(app_nonce)"
  private_file "${d}/priv"
  t "private_file: mode 0600" pass test "$(stat -c %a "${d}/priv")" == 600
  t "b64url: no padding, URL alphabet" pass test "$(printf '\xfb\xff' | b64url)" == "-_8"
  jh="$(printf '%s' '{"alg":"HS256","typ":"JWT"}' | b64url)"
  jp="$(printf '%s' '{"iss":"nexus-auth","aud":"nexus","sub":"u1","tenant":"romeo","role":"admin","iat":1000,"exp":4600}' | b64url)"
  jwt="${jh}.${jp}.AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_abcde"
  t "app_claims: the claims of a JWT" pass jq -e '.tenant=="romeo" and .exp==4600' <<<"$(app_claims <<<"${jwt}")"
  t "JQ_APP_CLAIMS: our claims for romeo" pass jq -e --arg t romeo "${JQ_APP_CLAIMS}" <<<"$(app_claims <<<"${jwt}")"
  t "JQ_APP_CLAIMS: another tenant" fail jq -e --arg t tango "${JQ_APP_CLAIMS}" <<<"$(app_claims <<<"${jwt}")"
  t "JQ_APP_CLAIMS: an email claim is PII" fail jq -e --arg t romeo "${JQ_APP_CLAIMS}" <<<"$(app_claims <<<"${jwt}" | jq -c '.email="a@example.com"')"
  t "JQ_APP_CLAIMS: the wrong audience" fail jq -e --arg t romeo "${JQ_APP_CLAIMS}" <<<"$(app_claims <<<"${jwt}" | jq -c '.aud="other"')"
  o="$(app_forge none <<<"${jwt}")"
  t "app_forge none: header alg none" pass jq -e '.alg=="none"' <<<"$(printf '%s' "${o%%.*}" | tr '_-' '/+' | base64 -d 2>/dev/null)"
  t "app_forge none: the same claims, an empty signature" pass test "${o#*.}" == "${jp}."
  o="$(app_forge badsig <<<"${jwt}")"
  t "app_forge badsig: the first signature character changed" pass test "${o}" == "${jh}.${jp}.BbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_abcde"
  t "app_forge badsig: a signature starting with B becomes A" pass test "$(app_forge badsig <<<"${jh}.${jp}.Bxyz")" == "${jh}.${jp}.Axyz"
  t "app_forge: not a JWT" fail app_forge badsig <<<"not-a-jwt"
  t "app_forge: an unknown kind" fail app_forge expired <<<"${jwt}"

  printf '%s' '{"type":"hello"}{"type":"message.created","message":{"id":"m-1","text":"x"}}{"type":"message.cre' >"${d}/ws1"
  t "app_ws_got: a message.created frame among others" pass app_ws_got "${d}/ws1" m-1
  t "app_ws_got: another message id" fail app_ws_got "${d}/ws1" m-2
  printf '%s' '{"type":"message.updated","message":{"id":"m-1"}}{"type":"message.created","message":"m-1"}' >"${d}/ws2"
  t "app_ws_got: another type, or a message that is not an object" fail app_ws_got "${d}/ws2" m-1
  : >"${d}/ws3"
  t "app_ws_got: no frame" fail app_ws_got "${d}/ws3" m-1
  t "app_ws_got: no file" fail app_ws_got "${d}/none" m-1
  cp "${d}/ws1" "${d}/ws1b"
  t "app_ws_wait: every client got it in time" pass app_ws_wait "$(app_now_ms)" m-1 "${d}/ws1" "${d}/ws1b"
  o="$(app_ws_wait "$(app_now_ms)" m-1 "${d}/ws1" "${d}/ws1b")"
  t "app_ws_wait: it names each client with its ms" pass grep -qxE 'ws1=[0-9]+ ws1b=[0-9]+' <<<"${o}"
  t "app_ws_wait: a frame later than APP_WS_SECONDS" fail app_ws_wait "$(($(app_now_ms) - APP_WS_SECONDS * 1000 - 500))" m-1 "${d}/ws1"
  o="$(APP_WS_SECONDS=0 app_ws_wait "$(app_now_ms)" m-1 "${d}/ws1" "${d}/ws3")"
  t "app_ws_wait: one client without the frame is none" pass test "${o#* }" == "ws3=none"
  st_ws0() { local APP_WS_SECONDS=0; app_ws_wait "$@"; }
  t "app_ws_wait: one client without the frame fails" fail st_ws0 "$(app_now_ms)" m-1 "${d}/ws1" "${d}/ws3"
  unset -f st_ws0
  o="$(app_now_ms)"
  t "app_now_ms: a number of ms that does not go back" pass test "${o}" -gt 0 -a "$(app_now_ms)" -ge "${o}"
  t "app_rt_pods_up: both Ready pods report a connection" pass test "$(app_rt_pods_up $'rg-a 1\nrg-b 3' 'rg-a rg-b')" == 2
  t "app_rt_pods_up: every client on one pod" pass test "$(app_rt_pods_up $'rg-a 4\nrg-b 0' 'rg-a rg-b')" == 1
  t "app_rt_pods_up: a pod that is not Ready does not count" pass test "$(app_rt_pods_up $'rg-a 2\nrg-old 2' 'rg-a rg-b')" == 1
  t "app_rt_pods_up: no series" pass test "$(app_rt_pods_up '' 'rg-a rg-b')" == 0

  printf '%s' '{"error":"room_full"}' >"${d}/b1"
  t "app_show: an error body as it is" pass test "$(app_show "${d}/b1")" == '{"error":"room_full"}'
  printf '%s' "{\"token\":\"${jwt}\",\"tokenType\":\"Bearer\",\"expiresAt\":\"2026-12-16T11:00:00Z\"}" >"${d}/b2"
  t "app_show: the login answer as its keys" pass test "$(app_show "${d}/b2")" == "{token, tokenType, expiresAt}"
  printf '%s' '{"error":"see e2e message abc"}' >"${d}/b3"
  t "app_show: an error that is not a code is keys only" pass test "$(app_show "${d}/b3")" == "{error}"
  printf 'not json' >"${d}/b4"
  t "app_show: not JSON is its size" pass test "$(app_show "${d}/b4")" == "(no JSON, 8 bytes)"
  o="$(APP_NONCE=qwertyuiopas app_shown_path '/search?q=qwertyuiopas')"
  t "app_shown_path: our word hidden" pass test "${o}" == '/search?q=<our word>'
  t "app_rows_split: each tenant holds its own message only" pass app_rows_split "1 0 3" "0 1 1"
  t "app_rows_split: tango holds romeo's message" fail app_rows_split "1 0 3" "1 1 2"
  t "app_rows_split: romeo's row is missing" fail app_rows_split "0 0 2" "0 1 1"
  t "app_rows_split: psql failed" fail app_rows_split "no-primary" "0 1 1"
  t "app_e2e_evidence: our own evidence" pass app_e2e_evidence 74-app-flow.txt
  t "app_e2e_evidence: the JWT vectors are not e2e evidence" fail app_e2e_evidence 73-jwt-vectors.txt
  t "app_e2e_evidence: nor the scan's own report" fail app_e2e_evidence 79-app-hygiene.txt
  t "app_e2e_evidence: an earlier milestone's" pass app_e2e_evidence 42-search-register.txt

  # app_hygiene_scan: registered values (a JWT, a message text, the search word), a bearer line, an alg-none token
  M8_VALUES="${d}/values"
  : >"${M8_VALUES}"
  m8_remember jwt "${jwt}"
  m8_remember text "e2e message st qwertyuiopas"
  m8_remember query qwertyuiopas
  printf '%s\n' 'GET /search 200 route=/search' "level=info q=qwertyuiopas" 'clean line' "auth=Bearer eyJhbGciOi" "$(app_forge none <<<"${jwt}")" \
    'body {"text":"e2e message st qwertyuiopas"}' "token ${jwt}" >"${d}/svc.log"
  o="$(app_hygiene_scan "${d}/svc.log")"
  t "app_hygiene_scan: the search word in a log" pass grep -qx "${d}/svc.log:2 query" <<<"${o}"
  t "app_hygiene_scan: a bearer header" pass grep -qx "${d}/svc.log:4 bearer-or-jwt" <<<"${o}"
  t "app_hygiene_scan: an alg-none token (two parts)" pass grep -qx "${d}/svc.log:5 bearer-or-jwt" <<<"${o}"
  t "app_hygiene_scan: a message text" pass grep -qx "${d}/svc.log:6 text" <<<"${o}"
  t "app_hygiene_scan: a registered JWT" pass grep -qx "${d}/svc.log:7 jwt" <<<"${o}"
  t "app_hygiene_scan: clean lines are not hits" fail grep -qE ':(1|3) ' <<<"${o}"
  t "app_hygiene_scan: never the value" fail grep -qE 'qwerty|eyJ' <<<"${o}"
  printf '%s\n' 'PASS [AC 33] romeo: POST /login 200 from auth' '  -> 201 x-nexus-service=messaging {id, channelId, authorId, text, createdAt}' >"${d}/clean.txt"
  t "app_hygiene_scan: our recorded shape is clean" fail grep -q . <<<"$(app_hygiene_scan "${d}/clean.txt")"

  # app_call against a stub curl: the JWT goes by header file, the body by --json @file; neither is recorded.
  printf 'HTTP/1.1 201 Created\r\nX-Nexus-Service: messaging\r\n' >"${d}/h201"
  printf 'HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n' >"${d}/h200"
  curl() {
    local a dfile="" ofile=""
    while [[ $# -gt 0 ]]; do a="$1"; shift; case "${a}" in -D) dfile="$1"; shift ;; -o) ofile="$1"; shift ;; *) echo "${a}" >>"${d}/curl-args" ;; esac; done
    cp "${ST_HEADERS}" "${dfile}"
    printf '%s' '{"id":"m-1"}' >"${ofile}"
    printf '%s' "${ST_CODE}"
  }
  private_file "${d}/auth.h"
  printf 'Authorization: Bearer %s\n' "${jwt}" >"${d}/auth.h"
  printf '%s' '{"channelId":"c","text":"e2e message st qwertyuiopas"}' >"${d}/msg.json"
  : >"${d}/curl-args"
  APP_AUTH_H[st]="${d}/auth.h" APP_HDR_MISSING="" APP_NONCE=qwertyuiopas
  : >"${ev}"
  EV="${ev}" ST_CODE=201 ST_HEADERS="${d}/h201" app_call st POST /messages "${d}/msg.json"
  t "app_call: the code and X-Nexus-Service" pass test "${AC_CODE}/${AC_SVC}" == 201/messaging
  t "app_call: the JWT by header file" pass grep -qx "@${d}/auth.h" "${d}/curl-args"
  t "app_call: the body by --json @file" pass grep -qx "@${d}/msg.json" "${d}/curl-args"
  t "app_call: the record names placeholders" pass grep -qF -e "-H @<st's bearer header> --json @<msg.json>" "${ev}"
  t "app_call: the record holds no JWT, text or path to TMP" fail grep -qE "eyJ|qwerty|${TMP}" "${ev}"
  t "app_call: the answer files are private" pass test "$(stat -c %a "${APP_B}")$(stat -c %a "${APP_H}")" == 600600
  EV="${ev}" ST_CODE=200 ST_HEADERS="${d}/h200" app_call st GET "/search?q=qwertyuiopas" "" none
  t "app_call none: no Authorization" fail grep -qx "@${d}/auth.h" <(tail -n 12 "${d}/curl-args")
  t "app_call: a 2xx without the header is counted for AC 32" pass test "${APP_HDR_MISSING}" == "GET /search?q=<our word> "
  t "app_call: the record hides our word" pass grep -qF '/search?q=<our word>' "${ev}"
  # AC 35: another tenant's JWT is the 5th argument, after an empty body.
  private_file "${d}/other.h"
  printf 'Authorization: Bearer %s\n' "${jwt}" >"${d}/other.h"
  APP_AUTH_H[st2]="${d}/other.h"
  : >"${d}/curl-args"
  EV="${ev}" ST_CODE=401 ST_HEADERS="${d}/h201" app_call st GET /channels "" st2
  t "app_call <t> GET <p> \"\" <other>: the other tenant's header file" pass grep -qx "@${d}/other.h" "${d}/curl-args"
  t "app_call <t> GET <p> \"\" <other>: no body" fail grep -qx -e --json "${d}/curl-args"
  t "app_call <t> GET <p> \"\" <other>: recorded as the other's header" pass grep -qF -e "-H @<st2's bearer header> --cacert" "${ev}"
  unset -f curl
  unset 'APP_AUTH_H[st]' 'APP_AUTH_H[st2]'
  APP_HDR_MISSING="" APP_NONCE=""
  M8_VALUES="${saved_values}"

  # hack/walkthrough.sh's timing limits (A.4, QA5: target 210s, fail over 270s), read by sourcing it: sourcing runs nothing.
  local walk="${ROOT}/hack/walkthrough.sh" rec="${ROOT}/hack/record-walkthrough.sh"
  st_walk() { bash -c 'source "$1" && walkthrough_timing_verdict "$2"' _ "${walk}" "$1"; }
  t "walkthrough.sh: sourcing it runs nothing" pass test -z "$(bash -c 'source "$1"' _ "${walk}" 2>&1)"
  t "walkthrough.sh: the target is 210s and the limit 270s" pass test "$(bash -c 'source "$1"; echo "${TARGET}/${LIMIT}"' _ "${walk}")" == 210/270
  t "walkthrough_timing_verdict: 209s passes" pass st_walk 209
  t "walkthrough_timing_verdict: 210s passes without a note" pass test -z "$(st_walk 210 2>&1)"
  t "walkthrough_timing_verdict: 211s passes" pass st_walk 211
  t "walkthrough_timing_verdict: 211s notes the target" pass grep -q 'over the 210s target' <<<"$(st_walk 211 2>&1)"
  t "walkthrough_timing_verdict: 270s passes" pass st_walk 270
  t "walkthrough_timing_verdict: 271s fails" fail st_walk 271
  t "walkthrough_timing_verdict: 271s names the limit" pass grep -q 'over the 270s limit' <<<"$(st_walk 271 2>&1)"
  unset -f st_walk

  # hack/record-walkthrough.sh --scan on made-up casts (asciicast v3: a header, then [interval, "o", text] events).
  st_cast() { # <file> <text>: a one-event cast
    { echo '{"version":3,"term":{"cols":110,"rows":30},"title":"TLM walkthrough"}'; jq -cn --arg x "$2" '[0.1,"o",$x]'; } >"$1"
  }
  st_cast "${d}/clean.cast" $'$ curl -s --json @setup.json https://nexus-premium.127.0.0.1.nip.io/setup\r\n  {"state":"active"}\r\n$ JWT=$(curl -s --json @login.json https://nexus-premium.127.0.0.1.nip.io/login | jq -r .token)\r\n  HTTP 200 (the JWT stays in $JWT)\r\n$ curl -s -H "Authorization: Bearer $JWT" https://nexus-premium.127.0.0.1.nip.io/channels\r\n  email: admin@example.com\r\n'
  t "record-walkthrough --scan: the walkthrough's sign-in lines are clean" pass "${rec}" --scan "${d}/clean.cast" "${d}/clean.rep"
  t "record-walkthrough --scan: the report ends TOTAL PASS" pass grep -qx 'TOTAL PASS' "${d}/clean.rep"
  t "record-walkthrough --scan: it checks for eyJ" pass grep -q '^PASS eyJ' "${d}/clean.rep"
  st_cast "${d}/jwt.cast" "  token: $(printf '%s' '{"alg":"HS256"}' | b64url).e30.sig"
  t "record-walkthrough --scan: a JWT (eyJ)" fail "${rec}" --scan "${d}/jwt.cast" "${d}/jwt.rep"
  t "record-walkthrough --scan: the eyJ verdict fails" pass grep -q '^FAIL eyJ (a JWT): 1' "${d}/jwt.rep"
  st_cast "${d}/bearer.cast" $'$ curl -H "Authorization: Bearer \e[1mey\e[0mabc" https://nexus-premium.127.0.0.1.nip.io/channels'
  t "record-walkthrough --scan: Bearer ey, escapes stripped" fail "${rec}" --scan "${d}/bearer.cast" "${d}/bearer.rep"
  t "record-walkthrough --scan: the Bearer verdict fails" pass grep -q '^FAIL Bearer ey (a bearer JWT): 1' "${d}/bearer.rep"
  st_cast "${d}/link.cast" 'open https://nexus-premium.127.0.0.1.nip.io/setup?k=v'
  t "record-walkthrough --scan: a setup link" fail "${rec}" --scan "${d}/link.cast" "${d}/link.rep"
  t "record-walkthrough --scan: the /setup? verdict fails" pass grep -q '^FAIL /setup? (a setup link): 1' "${d}/link.rep"
  t "record-walkthrough --scan: the report never holds the value" fail grep -q 'k=v' "${d}/link.rep"
  st_cast "${d}/pw.cast" 'the admin password is here'
  t "record-walkthrough --scan: the word password" fail "${rec}" --scan "${d}/pw.cast" "${d}/pw.rep"
  t "record-walkthrough --scan: no cast" fail "${rec}" --scan "${d}/none.cast"
  unset -f st_cast

  # The committed fixtures: the banned word, the ACME email and the real domain (hack/e2e/selftest/walkthrough).
  local w="${fx}/walkthrough"
  t "walkthrough fixtures: no file name holds the banned word" fail bash -c 'ls "$1" | grep -qi demo' _ "${w}"
  t "scan fixture clean.cast passes" pass "${rec}" --scan "${w}/clean.cast" "${d}/fx-clean.rep"
  t "scan fixture clean.cast: the report ends TOTAL PASS" pass grep -qx 'TOTAL PASS' "${d}/fx-clean.rep"
  t "scan fixture banned-word.cast fails" fail "${rec}" --scan "${w}/banned-word.cast" "${d}/fx-word.rep"
  t "scan fixture stray-error.cast fails" fail "${rec}" --scan "${w}/stray-error.cast" "${d}/fx-stray.rep"
  t "scan fixture stray-error.cast: the report names stray error output" pass grep -q 'stray error output' "${d}/fx-stray.rep"
  t "scan fixture acme-email.cast fails with no email set too (an address outside example.com)" fail env -u TLM_ACME_EMAIL "${rec}" --scan "${w}/acme-email.cast" "${d}/fx-mail0.rep"
  t "scan fixture acme-email.cast fails with the email set" fail env TLM_ACME_EMAIL=nobody@example.invalid "${rec}" --scan "${w}/acme-email.cast" "${d}/fx-mail.rep"
  t "scan fixture acme-email.cast: the report is written" pass test -s "${d}/fx-mail.rep"
  t "scan fixture acme-email.cast: the report never holds the local part" fail grep -qi nobody "${d}/fx-mail.rep"
  t "scan fixture acme-email.cast: the report never holds the domain" fail grep -qi invalid "${d}/fx-mail.rep"
  t "scan fixture real-domain.cast fails by default" fail env -u TLM_ROOT_DOMAIN "${rec}" --scan "${w}/real-domain.cast" "${d}/fx-real0.rep"
  t "scan fixture real-domain.cast passes with TLM_ROOT_DOMAIN set" pass env TLM_ROOT_DOMAIN=tenants.example.test "${rec}" --scan "${w}/real-domain.cast" "${d}/fx-real1.rep"

  # platform-up --render-only with the ACME variables prints neither the email nor the token, and names the issuer.
  mkdir -p "${d}/bin"
  printf '#!/usr/bin/env bash\nif [[ "$*" == *tlm-acme-email* ]]; then echo nobody@example.invalid; else echo FAKE-TOKEN-123; fi\n' >"${d}/bin/gcloud"
  chmod +x "${d}/bin/gcloud"
  rp_render() { PATH="${d}/bin:${PATH}" env TLM_ROOT_DOMAIN=tenants.example.test TLM_ACME_EMAIL_GCP_SECRET=projects/test-project/secrets/tlm-acme-email \
    TLM_CLOUDFLARE_TOKEN_GCP_SECRET=projects/test-project/secrets/tlm-cloudflare-api-token "${ROOT}/hack/platform-up.sh" --render-only; }
  rp_render >"${d}/render.out" 2>&1
  t "platform-up --render-only with the GCP variables: exits 0" pass rp_render
  t "platform-up --render-only: the output names tlm-acme-cloudflare" pass grep -q 'tlm-acme-cloudflare' "${d}/render.out"
  t "platform-up --render-only: no email in the output" fail grep -qiE 'nobody|invalid' "${d}/render.out"
  t "platform-up --render-only: no token in the output" fail grep -q 'FAKE-TOKEN-123' "${d}/render.out"
  t "platform-up --render-only: the email shows as <redacted>" pass grep -q '<redacted>' "${d}/render.out"
  unset -f rp_render

  # ensure_token_secret with stub gcloud and kubectl: a failed pipe leaves no Secret, and an empty Secret is replaced.
  # The stub kubectl keeps the Secret in $SD/secret; its create writes the file even when stdin is empty, as the real one does.
  mkdir -p "${d}/tsbin" "${d}/tsstate"
  cat >"${d}/tsbin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"get namespace"*) exit 0 ;;
  *"get secret"*"-o name"*) [[ -f "${SD}/secret" ]] ;;
  *"get secret"*go-template*) [[ -f "${SD}/secret" ]] && wc -c <"${SD}/secret" | tr -d ' ' ;;
  *"create secret"*) cat >"${SD}/secret" ;;
  *"delete secret"*) rm -f "${SD}/secret" ;;
esac
STUB
  printf '#!/usr/bin/env bash\nif [[ "${GCLOUD_FAIL:-0}" == 1 ]]; then exit 1; fi\nprintf FAKE-TOKEN-123\n' >"${d}/tsbin/gcloud"
  chmod +x "${d}/tsbin/kubectl" "${d}/tsbin/gcloud"
  ts_run() { # <GCLOUD_FAIL>: runs ensure_token_secret from a sourced platform-up in a clean shell
    PATH="${d}/tsbin:${PATH}" SD="${d}/tsstate" GCLOUD_FAIL="$1" TLM_CLOUDFLARE_TOKEN_SECRET=cloudflare-api-token \
      TLM_CLOUDFLARE_TOKEN_GCP_SECRET=projects/test-project/secrets/tlm-cloudflare-api-token \
      bash -c 'source "$1/hack/platform-up.sh" && ensure_token_secret' _ "${ROOT}" >"${d}/ts.out" 2>&1
  }
  rm -f "${d}/tsstate/secret"
  t "ensure_token_secret: a failing gcloud makes it exit non-zero" fail ts_run 1
  t "ensure_token_secret: a failing gcloud leaves no Secret" fail test -e "${d}/tsstate/secret"
  : >"${d}/tsstate/secret"
  t "ensure_token_secret: an empty existing Secret is recreated" pass ts_run 0
  t "ensure_token_secret: the recreated Secret is not empty" pass test -s "${d}/tsstate/secret"
  printf 'KEEP' >"${d}/tsstate/secret"
  t "ensure_token_secret: a non-empty existing Secret is kept without calling gcloud" pass ts_run 1
  t "ensure_token_secret: the kept Secret is unchanged" pass grep -qx KEEP "${d}/tsstate/secret"
  : >"${d}/tsstate/secret"
  t "ensure_token_secret: an empty Secret and a failing gcloud exits non-zero" fail ts_run 1
  t "ensure_token_secret: that failure leaves no Secret" fail test -e "${d}/tsstate/secret"
  t "ensure_token_secret: the output never holds the token" fail grep -q FAKE-TOKEN-123 "${d}/ts.out"
  unset -f ts_run
}
