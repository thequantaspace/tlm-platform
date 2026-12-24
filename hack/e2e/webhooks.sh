# shellcheck shell=bash
# Copyright 2026 The TLM Authors
# SPDX-License-Identifier: Apache-2.0
#
# The "webhooks" and "conflict" groups of hack/tenant-e2e.sh.
#   webhooks (webhooks 6 to 37, 45 to 58)  the validating webhooks for Tenants and ServiceBlueprints: defaulting,
#                                          every validation rule through the webhook and the CEL schema, the
#                                          webhook's certificates and their renewal, metrics, denial logs, and
#                                          the schema rules that still hold while the webhook is down.
#   conflict (conflict 38 to 44)           two Tenants that claim one subdomain: the older one keeps the host, the
#                                          other reports SubdomainConflict and gets no route.
# tenant-e2e.sh sources this file after its own helpers (k, cmd, quiet, note, check, wait_until, ev_open, gw,
# promq, tenant_json, cond, tenant_ready, ...), so nothing here runs on its own.
#
# The object names and messages below are the operator's. If the build changes one, change it here, in the
# constants and message builders below, and nowhere else.
#
# Hygiene, on top of tenant-e2e.sh's: every manifest we record has its spec.admin replaced by placeholders, and
# every API answer we record passes through redact_pii, so no admin email or name reaches the evidence. The
# matchers always read the unredacted answer. We read the webhook TLS Secret only for its public ca.crt and
# tls.crt keys, never tls.key. While the validating webhook configuration is removed, WEBHOOK_REMOVED is 1 and
# the EXIT trap puts it back.

WH_CONFIG=tlm-tenant-operator
WH_SERVICE=tlm-tenant-operator
WH_TENANT=vtenant.tlm.quantaspace.com
WH_BLUEPRINT=vserviceblueprint.tlm.quantaspace.com
WH_TENANT_PATH=/validate-tlm-quantaspace-com-v1alpha1-tenant
WH_BLUEPRINT_PATH=/validate-tlm-quantaspace-com-v1alpha1-serviceblueprint
WH_CA_CERT=tlm-tenant-operator-ca
WH_SERVING_CERT=tlm-tenant-operator-serving
WH_TLS_SECRET=tlm-tenant-operator-tls
WH_METRICS_JOB=tlm-tenant-operator
E2E_LABEL=tlm.quantaspace.com/e2e
SEL_LABEL=e2e.tlm.quantaspace.com/selected
NEEDS_LABEL=e2e.tlm.quantaspace.com/needs-notification
SEL_STRING="${SEL_LABEL}=true"   # LabelSelectorAsSelector(...).String() of e2e-selected's selector
CONFLICT_MAX_ROUTE_SECONDS=60    # conflict 39: a loser's route, if any, is gone within this
HOLD_FINALIZER=e2e.tlm.quantaspace.com/hold   # a dummy finalizer the outage step removes while the webhook is down

# Fixture Tenants. H, HS and HL are minimal (every optOut catalog blueprint disabled), so they provision only a
# namespace. alpha and beta are full Tenants, because conflict 39 and 42 need traffic.
H=e2e-hooks HS=e2e-hooks-sub HL=e2e-hooks-sel R=e2e-ratchet
CA_T=alpha CB_T=beta CONFLICT_SUB=shared
PII_NAMES='Ada|Lovelace|Jane|Doe|Zelda|Quillfeather'
FIXTURE_ADMIN='{"firstName":"Zelda","lastName":"Quillfeather","email":"admin@example.com"}'

BP_NAME_RE='^[a-z][a-z0-9]*(-[a-z][a-z0-9]*)*$'
NAME63="a$(printf '%062d' 0 | tr 0 b)"
NAME64="${NAME63}c"
BP_NAMES_DENIED=(video.calls video--calls -video video- video-2 2fa-login Video-Calls "${NAME64}")
BP_NAMES_ACCEPTED=(video-calls s3-proxy realtime-gateway "${NAME63}")

M="${TMP}/m"                      # manifests we generate; recorded commands name them as $M/<file>
OUT="" RC=0                       # the last request's answer and exit status (try)
DOC_N=0
WEBHOOK_REMOVED=0
WEBHOOK_BACKUP="${TMP}/vwc-backup.json"
WEBHOOK_GROUPS_RAN=0
WATCH_PID="" SAMPLER_PID="" PF_PID=""
HELD_TENANTS=0                    # 1 while a Tenant of ours holds HOLD_FINALIZER
ECHO_CREATED=0
MINIMAL_FEATURES='{}'
T2_DOC="" PROBE_BASE=""
METRICS_BEFORE_DENIALS="" METRICS_BEFORE_ADMISSIONS="" METRICS_PODS=""
declare -A DENIED=()      # "<kind>/<rule>" -> webhook denials we saw in this run
declare -A DENIED_REQ=()  # kind -> webhook-denied requests we saw in this run

# ---------------------------------------------------------------------------------------------------
# Messages. Each prints the exact Error() text of one rule.

M_EMAIL='spec.admin.email: Invalid value: must be a plain address local@domain, where local is a dot-atom and domain is a DNS name'
M_TNAME='metadata.name must be a DNS label of at most 56 characters, so that tenant-<name> is a namespace name'
M_IMMUTABLE='subdomain is immutable'
M_BP_NAME="metadata.name must be lowercase segments joined by single '-', each starting with a letter, at most 63 characters"
M_DEPENDS_SELF='spec.dependsOn must not list the blueprint itself'
M_PARAM_NAME='parameter names are letters and digits starting with a letter, so valueMapping can reference them'
M_BOUNDS='minimum must be less than or equal to maximum'
M_BOUNDS_TYPE='minimum and maximum apply only to integer and number parameters'
m_unknown() { printf 'spec.features[%s]: Invalid value: "%s": no ServiceBlueprint has this name' "$1" "$1"; }
# m_plan <key> <plan> <eligible plans> <".enabled" or "">
m_plan() { printf 'spec.features[%s]%s: Forbidden: ServiceBlueprint %s is not available on plan %s (eligible plans: %s)' "$1" "$4" "$1" "$2" "$3"; }
# m_selector <key> <selector> <".enabled" or "">
m_selector() { printf 'spec.features[%s]%s: Forbidden: ServiceBlueprint %s applies only to Tenants whose labels match %s' "$1" "$3" "$1" "$2"; }
# m_dep_disabled <dependency> <dependents, sorted, ", "-joined>
# The operator says "which applies" for one dependent and "which apply" for several.
m_dep_disabled() {
  local verb=apply
  [[ "$2" == *,* ]] || verb=applies
  printf 'spec.features[%s].enabled: Forbidden: %s is required by %s, which %s to this Tenant' "$1" "$1" "$2" "${verb}"
}
m_dep_optin() { printf 'spec.features[%s].enabled: Required value: %s is optIn and is required by %s, which applies to this Tenant; enable %s or disable %s' "$1" "$1" "$2" "$1" "$2"; }
m_dep_plan() { printf 'spec.plan: Invalid value: "%s": %s is not available on plan %s and is required by %s, which applies to this Tenant' "$1" "$2" "$1" "$3"; }
m_dep_selector() { printf 'metadata.labels: Forbidden: %s applies only to Tenants whose labels match %s and is required by %s, which applies to this Tenant' "$1" "$2" "$3"; }
m_param() { printf 'spec.features[%s].parameters.%s: %s' "$1" "$2" "$3"; }
m_taken() { printf 'spec.subdomain: Invalid value: "%s": already used by Tenant %s' "$1" "$2"; }
m_conflict() { printf 'subdomain %s is held by Tenant %s, which was created first; this Tenant gets no HTTPRoute until %s is deleted' "$1" "$2" "$2"; }
m_vm() { printf 'spec.valueMapping[%s]: Invalid value: "%s": ' "$1" "$2"; }

# ---------------------------------------------------------------------------------------------------
# Matchers and pure helpers (all covered by --self-test)

# denial_matches <text> <pattern ...>: every pattern occurs in the text; a "re:" prefix makes it an ERE.
denial_matches() {
  local text="$1" p
  shift
  for p in "$@"; do
    if [[ "${p}" == re:* ]]; then grep -qE -- "${p#re:}" <<<"${text}" || return 1; else grep -qF -- "${p}" <<<"${text}" || return 1; fi
  done
}

# Who denied a request is read from the API server's Status, not from kubectl's text: for a reason-Invalid
# Status with field causes, kubectl prints "The <Kind> \"<name>\" is invalid: <field>: <message>" whether the
# webhook or the schema refused it. Only the Status message tells them apart: the API server starts a webhook
# refusal with "admission webhook \"<name>\" denied the request: ". The causes are the field errors themselves.
JQ_ST_WEBHOOK='.kind=="Status" and .status=="Failure" and ((.message // "")|startswith("admission webhook \"" + $wh + "\" denied the request: "))'
JQ_ST_SCHEMA='.kind=="Status" and .status=="Failure" and .reason=="Invalid" and ((.message // "")|test("admission webhook|failed calling webhook")|not)'
status_by_webhook() { jq -e --arg wh "$2" "${JQ_ST_WEBHOOK}" <<<"$1" >/dev/null 2>&1; }  # <Status JSON> <webhook>
status_by_schema() { jq -e "${JQ_ST_SCHEMA}" <<<"$1" >/dev/null 2>&1; }                 # the API server's own rules
webhook_down() { grep -qF -- "failed calling webhook \"$2\"" <<<"$1"; }                  # the API server could not ask it

# causes_match <Status JSON> <exact|loose> <pattern ...>: the Status's field causes, each read as "<field>: <message>".
# exact (webhook rules): there are as many causes as patterns, and each pattern equals one cause. loose (schema
# rules, whose wording is the API server's): each pattern is a substring of some cause. A "re:" pattern is an ERE
# that some cause must match, in either mode.
causes_match() {
  local st="$1" mode="$2" p c found causes=()
  shift 2
  mapfile -t causes < <(jq -r '.details.causes[]?|"\(.field // ""): \(.message // "")"' <<<"${st}" 2>/dev/null)
  [[ ${#causes[@]} -gt 0 ]] || return 1
  [[ "${mode}" != exact || ${#causes[@]} -eq $# ]] || return 1
  for p in "$@"; do
    found=1
    for c in "${causes[@]}"; do
      if [[ "${p}" == re:* ]]; then grep -qE -- "${p#re:}" <<<"${c}" && found=0
      elif [[ "${mode}" == exact ]]; then [[ "${c}" == "${p}" ]] && found=0
      else [[ "${c}" == *"${p}"* ]] && found=0; fi
    done
    [[ "${found}" -eq 0 ]] || return 1
  done
}

# user_view_ok <kubectl output> <Kind> <pattern ...>: what a user sees for a refused request: kubectl's
# "The <Kind> \"<name>\" is invalid: " and every pattern (re: patterns lose their ^ and $ anchors here).
user_view_ok() {
  local text="$1" kind="$2" p
  shift 2
  grep -qF -- "The ${kind} \"" <<<"${text}" && grep -qF -- '" is invalid: ' <<<"${text}" || return 1
  for p in "$@"; do
    if [[ "${p}" == re:* ]]; then p="${p#re:^}"; p="${p%\$}"; grep -qE -- "${p#re:}" <<<"${text}" || return 1
    else grep -qF -- "${p}" <<<"${text}" || return 1; fi
  done
}

# status_json <stdout file> <stderr file>: the response of a kubectl --raw request run with -v=9. stdout when it is
# JSON (a success); otherwise the last response body -v=9 logged. kubectl v1.37 logs it as a structured klog value
# over several lines, the JSON on the line after the header with a leading tab:
#   I1213 21:39:46.320072 3094257 create.go:107] "Response Body" body=<
#   	{"kind":"Status",...}
#    >
# When the body has no trailing newline, v1.37 logs it on one line as a quoted string instead:
#   I1213 21:49:43.605299 3147477 create.go:107] "Response Body" body="{\"kind\":\"Status\",...}"
# Older kubectl logs one line: ...] Response Body: {"kind":"Status",...}. We read all three.
status_json() {
  if jq -e 'type=="object"' "$1" >/dev/null 2>&1; then jq -c . "$1"; return; fi
  awk 'take { sub(/^\t/, ""); body = $0; take = 0; next }
       /"Response Body" body=</ { take = 1; next }
       /"Response Body" body="/ { b = $0; sub(/.*"Response Body" body=/, "", b); body = "Q" b; next }
       /Response Body: / { b = $0; sub(/.*Response Body: /, "", b); body = b }
       END { if (body != "") print body }' "$2" 2>/dev/null |
    while IFS= read -r line; do
      if [[ "${line}" == Q* ]]; then jq -r . <<<"${line#Q}"; else printf '%s\n' "${line}"; fi   # a quoted klog value
    done | jq -c . 2>/dev/null
}

re_escape() { sed -E 's#[][\.^$*+?(){}|]#\\&#g' <<<"$1"; }   # a literal string as an ERE

bp_name_ok() { [[ ${#1} -le 63 && "$1" =~ ${BP_NAME_RE} ]]; }

same_second() { [[ -n "$1" && "$1" == "$2" ]]; }

redact_pii() {
  sed -E -e 's/[A-Za-z0-9._%+"-]+@[A-Za-z0-9.[-]+[]A-Za-z0-9]/<email>/g' -e "s/\\b(${PII_NAMES})\\b/<name>/g"
}

# pii_scan <file ...>: file:line of every line holding an email address or an admin name we use; never the line.
# Our own lines in the evidence are skipped: recorded commands ("$ ...") and verdict titles ("PASS [", "FAIL ["),
# which name the patterns we grep for (for example the webhooks 53 grep "...|Lovelace|Doe").
pii_scan() {
  grep -nHE -e '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}' -e "\\b(${PII_NAMES})\\b" "$@" 2>/dev/null |
    grep -vE '^[^:]+:[0-9]+:(\$ |PASS \[|FAIL \[)' | cut -d: -f1,2
}

# counter_rose <before> <after> <at least>: after - before >= at least, all numbers.
counter_rose() {
  awk -v a="$1" -v b="$2" -v m="$3" 'BEGIN { if (a !~ /^[0-9.e+]+$/ || b !~ /^[0-9.e+]+$/) exit 1; exit !(b - a >= m) }'
}
counter_same() { counter_rose "$1" "$2" 0 && counter_rose "$2" "$1" 0; }   # <a> <b>: both numbers, equal

# denials_missing <before> <after> <expected>: each argument holds "<kind>/<rule> <value>" lines. Prints every
# expected key whose counter did not rise by at least 1 from before to after (a missing before is 0).
denials_missing() {
  awk 'FNR == 1 { f++ } f == 1 { b[$1] = $2; next } f == 2 { a[$1] = $2; next }
       { if (!(($1 in a) && a[$1] - b[$1] >= 1)) print $1 " (before " ($1 in b ? b[$1] : 0) ", after " ($1 in a ? a[$1] : "none") ", we saw " $2 ")" }' \
    <(printf '%s\n' "$1") <(printf '%s\n' "$2") <(printf '%s\n' "$3" | grep .)
}

# route_samples_ok <samples file> <host> <owner namespace> <max seconds>: the samples file has "<epoch> <ns> <route>
# <hostnames>" lines and "<epoch> --" after each sample. True when no other namespace carried the host, or each
# that did carried it for at most <max seconds> and not in the last sample.
route_samples_ok() {
  awk -v h="$2" -v own="$3" -v max="$4" '
    $2 == "--" { last = $1; delete cur_seen; for (n in cur) cur_seen[n] = 1; delete cur; next }
    { n = split($4, hs, ","); for (i = 1; i <= n; i++) if (hs[i] == h && $2 != own) { if (!($2 in first)) first[$2] = $1; lastseen[$2] = $1; cur[$2] = 1 } }
    END { bad = 0; for (ns in first) { if (lastseen[ns] - first[ns] > max) bad = 1; if (ns in cur_seen) bad = 1 } exit bad }' "$1"
}

# merge_doc <base JSON> <merge patch JSON>: an object merge, as a merge patch without nulls would do it.
merge_doc() { jq -c --argjson p "$2" '. * $p' <<<"$1"; }

# jq rules, shared with --self-test.
# One TLM webhook (args name, path, res, svc, ns): webhooks 26 (sideEffects), 27 (no status), 28 (no DELETE), 45, 48, 49.
JQ_WEBHOOK_SHAPE='[.webhooks[]|select(.name==$name)] as $w | ($w|length==1) and ($w[0]|
  .clientConfig.service.name==$svc and .clientConfig.service.namespace==$ns and .clientConfig.service.path==$path and
  ((.clientConfig.service.port // 443)==443) and ((.clientConfig.caBundle // "")|length>0) and
  .failurePolicy=="Fail" and .sideEffects=="None" and (.timeoutSeconds<=10) and .admissionReviewVersions==["v1"] and
  .matchPolicy=="Equivalent" and (.rules|length==1) and
  (.rules[0]|((.operations|sort)==["CREATE","UPDATE"]) and .resources==[$res] and .apiGroups==["tlm.quantaspace.com"] and .apiVersions==["v1alpha1"]) and
  ((.objectSelector // {})|((.matchLabels // {})|length==0) and ((.matchExpressions // [])|length==0)))'
# Both webhooks skip objects being deleted: a matchCondition on the deletionTimestamp.
JQ_SKIPS_DELETING='(.webhooks|length==2) and (.webhooks|all([.matchConditions[]?|select(.expression|test("!\\s*has\\(object\\.metadata\\.deletionTimestamp\\)"))]|length==1))'
JQ_VWC_PRINT='del(.metadata.managedFields, .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"])|.webhooks[]?.clientConfig.caBundle |= (if (. // "") == "" then "<empty>" else "<\(length) base64 characters>" end)'
# The loser of a subdomain conflict (args sub, msg).
JQ_LOSER='[.status.conditions[]?|select(.type=="IngressReady")][0] as $c | ($c.status=="False") and ($c.reason=="SubdomainConflict") and
  ($c.message==$msg) and ([.status.conditions[]?|select(.type=="TenantReady")][0].status=="False") and
  (.status.phase=="Degraded") and ((.status.url // "")=="") and .spec.subdomain==$sub'
# The holder (arg host): no SubdomainConflict, and the URL is its host.
JQ_HOLDER='([.status.conditions[]?|select(.type=="IngressReady" and .reason=="SubdomainConflict")]|length==0) and .status.url==("https://"+$host)'
# A denial log line (webhooks 53): kind, name, operation and rule IDs, and tenant for Tenants. Values never appear.
JQ_DENIAL_LINE='(.kind|type=="string") and ((.name // "")|length>0) and (.operation=="CREATE" or .operation=="UPDATE") and
  ((.reasons|type)=="array") and ((.reasons|length)>0) and (if .kind=="Tenant" then .tenant==.name else true end)'
# "<group> <resource> <verb>" for every rule of a ClusterRole (nonResourceURLs as "- <url> <verb>").
JQ_RBAC_TRIPLES='.rules[]|. as $r|$r.verbs[] as $v|((($r.apiGroups // [])[] as $g|($r.resources // [])[]|"\($g) \(.) \($v)"),
  (($r.nonResourceURLs // [])[]|"- \(.) \($v)"))'
RBAC_FORBIDDEN_RE=' (secrets|certificates|issuers|clusterissuers|validatingwebhookconfigurations|mutatingwebhookconfigurations) '
# Prometheus: the operator's scrape target is HTTPS and up (webhooks 54).
JQ_METRICS_TARGET='[.data.activeTargets[]|select(.labels.job==$job and .labels.namespace==$ns)] as $t |
  ($t|length>=1) and ($t|all(.scrapeUrl|startswith("https://"))) and ($t|all(.health=="up"))'

# rbac_clean <ClusterRole JSON>: the role has rules, and no triple touches Secrets, certificates, issuers or
# webhook configurations (webhooks 55).
rbac_clean() {
  jq -e '.rules|length>0' <<<"$1" >/dev/null || return 1
  ! jq -r "${JQ_RBAC_TRIPLES}" <<<"$1" | sed 's/^/ /;s/$/ /' | grep -qE "${RBAC_FORBIDDEN_RE}"
}

# ---------------------------------------------------------------------------------------------------
# Requests and their verdicts

# try <shell text>: records and runs one request. OUT holds stdout and stderr, RC the status. The evidence copy
# goes through redact_pii; the matchers read OUT.
try() {
  printf '$ %s\n' "$1" >>"${EV}"
  OUT="$(eval "$1" 2>&1)"
  RC=$?
  printf '%s\n' "${OUT}" | redact_pii | tee -a "${EV}"
  note "  (exit ${RC})"
}

# api_request <POST|PUT> <plural> <file> [name]: one server dry-run (dryRun=All) of the object in <file> through
# kubectl --raw, run with -v=9 so we get the API server's own response (-v=8 truncates bodies over about 1 KB,
# which cuts a Status with several or long causes). ST holds that response (a Status when it
# fails), ST_RC kubectl's exit status. We record the command and the Status (admin redacted); for a success only
# the kind and name, never the object. The -v=9 log stays in our private temp directory and is deleted.
ST="" ST_RC=0
api_request() {
  local verb="$1" plural="$2" file="$3" name="${4:-}" path sub=create
  [[ "${verb}" == PUT ]] && sub=replace
  path="/apis/tlm.quantaspace.com/v1alpha1/${plural}${name:+/${name}}?dryRun=All"
  printf '$ k %s --raw '"'"'%s'"'"' -f %s -v=9   # we keep only the response body\n' "${sub}" "${path}" "${file/#"${M}"/\$M}" >>"${EV}"
  kubectl --context "${CONTEXT}" --request-timeout=30s "${sub}" --raw "${path}" -f "${file}" -v=9 >"${TMP}/raw.out" 2>"${TMP}/raw.err"
  ST_RC=$?
  ST="$(status_json "${TMP}/raw.out" "${TMP}/raw.err")"
  rm -f "${TMP}/raw.out" "${TMP}/raw.err"
  if jq -e '.kind=="Status"' <<<"${ST}" >/dev/null 2>&1; then
    jq -c '{kind, status, reason, code, message, details}' <<<"${ST}" | redact_pii | tee -a "${EV}"
  else
    printf '%s\n' "$(jq -c '{kind, name: .metadata.name, result: "accepted (object not recorded)"}' <<<"${ST}" 2>/dev/null || echo "no response body")" | tee -a "${EV}"
  fi
  note "  (exit ${ST_RC})"
}

kind_of() { case "$1" in tenants) echo Tenant ;; serviceblueprints) echo ServiceBlueprint ;; *) echo "$1" ;; esac; }

# verdict_status <label> <by: tenant|blueprint|schema> <rule IDs|-> <case> <pattern ...>: judges ST. Denied by a
# webhook means a failed request whose Status message starts with that webhook's prefix and whose causes are
# exactly the patterns; denied by the schema means a reason-Invalid Status without that prefix whose causes hold
# the patterns. A webhook denial also counts toward the webhooks 53 and 54 checks.
verdict_status() {
  local ac="$1" by="$2" rules="$3" desc="$4" ok=0 r kind=""
  shift 4
  [[ "${ST_RC}" -ne 0 ]] || ok=1
  case "${by}" in
    tenant) kind=Tenant; status_by_webhook "${ST}" "${WH_TENANT}" || ok=1; causes_match "${ST}" exact "$@" || ok=1 ;;
    blueprint) kind=ServiceBlueprint; status_by_webhook "${ST}" "${WH_BLUEPRINT}" || ok=1; causes_match "${ST}" exact "$@" || ok=1 ;;
    schema) status_by_schema "${ST}" || ok=1; causes_match "${ST}" loose "$@" || ok=1 ;;
  esac
  if [[ "${ok}" -eq 0 && -n "${kind}" ]]; then
    DENIED_REQ[${kind}]=$((${DENIED_REQ[${kind}]:-0} + 1))
    for r in ${rules}; do [[ "${r}" == - ]] || DENIED[${kind}/${r}]=$((${DENIED[${kind}/${r}]:-0} + 1)); done
  fi
  check "${ac}" "denied by ${by}: ${desc}" "${ok}" "$([[ ${ok} -eq 0 ]] || printf 'exit %s; want causes: %s' "${ST_RC}" "$*" | redact_pii)"
}

# user_view <label> <case> <shell text> <Kind> <pattern ...>: runs the request as a user would, with kubectl, and
# checks that it fails with kubectl's "is invalid" text holding every pattern.
user_view() {
  local ac="$1" desc="$2" sh="$3" kind="$4" ok=0
  shift 4
  try "${sh}"
  [[ "${RC}" -ne 0 ]] && user_view_ok "${OUT}" "${kind}" "$@" || ok=1
  check "${ac}" "kubectl shows the refusal: ${desc}" "${ok}" "$([[ ${ok} -eq 0 ]] || echo "exit ${RC}")"
}

# deny_create <label> <by> <rule IDs|-> <case> <plural> <file under $M> <pattern ...>: a raw dry-run create judged
# by its Status, then the same request as a user makes it, recorded as kubectl prints it (USER_VIEW, or by
# default kubectl apply --dry-run=server -f $M/<file>).
deny_create() {
  local ac="$1" by="$2" rules="$3" desc="$4" plural="$5" file="$6" rc=0
  shift 6
  api_request POST "${plural}" "${M}/${file}"
  verdict_status "${ac}" "${by}" "${rules}" "${desc}" "$@" || rc=1
  user_view "${ac}" "${desc}" "${USER_VIEW:-k apply --dry-run=server -f \$M/${file}}" "$(kind_of "${plural}")" "$@" || rc=1
  return "${rc}"
}

# deny_update <label> <by> <rule IDs|-> <case> <plural> <name> <jq filter> <user shell> <pattern ...>: the stored
# object changed by the filter, sent as a raw dry-run PUT and judged by its Status; then the user's own request
# (a patch, label or apply, real or dry-run as written), which must fail with kubectl's text.
deny_update() {
  local ac="$1" by="$2" rules="$3" desc="$4" plural="$5" name="$6" filter="$7" sh="$8" f
  shift 8
  f="$(next_doc)-put.json"
  printf '$ %s\n' "k get ${plural} ${name} -o json | jq '${filter}' > \$M/${f}" >>"${EV}"
  mkdir -p "${M}"
  k get "${plural}" "${name}" -o json 2>/dev/null | jq -c "del(.metadata.managedFields)|${filter}" >"${M}/${f}"
  api_request PUT "${plural}" "${M}/${f}" "${name}"
  local rc=0
  verdict_status "${ac}" "${by}" "${rules}" "${desc}" "$@" || rc=1
  user_view "${ac}" "${desc}" "${sh}" "$(kind_of "${plural}")" "$@" || rc=1
  return "${rc}"
}

# expect_allowed <label> <case> <shell text> [pattern ...]: a zero exit, no refusal, and every pattern (warnings).
expect_allowed() {
  local ac="$1" desc="$2" sh="$3" ok=0
  shift 3
  try "${sh}"
  [[ "${RC}" -eq 0 ]] && ! grep -qE 'denied the request|failed calling webhook| is invalid' <<<"${OUT}" || ok=1
  denial_matches "${OUT}" "$@" || ok=1
  check "${ac}" "accepted: ${desc}" "${ok}" "$([[ ${ok} -eq 0 ]] || echo "exit ${RC}")"
}

yaml2json() { python3 -I -c 'import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))' "$1"; }

JQ_REDACT='def r: if .kind=="Tenant" and (.spec.admin|type)=="object" then .spec.admin={firstName:"<name>",lastName:"<name>",email:"<email>"} else . end;
  if .kind=="List" then .items|=map(r) else r end'

# doc <file> <JSON>: saves a manifest as $M/<file> and records it, admin redacted.
doc() {
  mkdir -p "${M}"
  printf '%s\n' "$2" >"${M}/$1"
  printf '# manifest $M/%s: %s\n' "$1" "$(jq -c "${JQ_REDACT}" <<<"$2" | redact_pii)" >>"${EV}"
}

# tenant_new <name> <subdomain> [jq filter]: a Tenant with the fixture admin and the e2e label. In the filter,
# $min is MINIMAL_FEATURES (every optOut catalog blueprint disabled).
tenant_new() {
  jq -cn --arg n "$1" --arg s "$2" --argjson a "${FIXTURE_ADMIN}" --arg l "${E2E_LABEL}" --argjson min "${MINIMAL_FEATURES}" \
    '{apiVersion:"tlm.quantaspace.com/v1alpha1",kind:"Tenant",metadata:{name:$n,labels:{($l):"true"}},
      spec:{displayName:$n,subdomain:$s,admin:$a}} | '"${3:-.}"
}

# bp_new <name> [jq filter]: a valid test ServiceBlueprint (optIn, made-up kind) to vary one field of.
bp_new() {
  jq -cn --arg n "$1" --arg l "${E2E_LABEL}" \
    '{apiVersion:"tlm.quantaspace.com/v1alpha1",kind:"ServiceBlueprint",metadata:{name:$n,labels:{($l):"true"}},
      spec:{target:{apiVersion:"e2e.example.test/v1alpha1",kind:"E2eWidget"},eligibility:{plans:["free","subscription"]},
      defaultEnablement:"optIn",valueMapping:{tenantName:"tenant.name"},readiness:{condition:"Deployed"}}} | '"${2:-.}"
}

# bp_merge <name> <merge patch JSON>: bp_new with the patch merged in. Use this, not a filter, for values that
# need quoting: a filter argument is jq code, so a JSON document passed there replaces the whole blueprint.
bp_merge() { merge_doc "$(bp_new "$1")" "$2"; }

# probe <merge patch>: the T2 Tenant spec as a new Tenant e2e-probe (dry-run only), with the patch merged in.
probe() { merge_doc "${PROBE_BASE}" "$1"; }

next_doc() { DOC_N=$((DOC_N + 1)); echo "d${DOC_N}"; }

# denied_create / allowed_create <label> <rule IDs> <case> <merge patch> [patterns]: a dry-run create of a probe.
denied_create() {
  local ac="$1" rules="$2" desc="$3" f
  f="$(next_doc).json"
  doc "${f}" "$(probe "$4")"
  shift 4
  deny_create "${ac}" tenant "${rules}" "${desc}" tenants "${f}" "$@"
}
allowed_create() {
  local ac="$1" desc="$2" f
  f="$(next_doc).json"
  doc "${f}" "$(probe "$3")"
  shift 3
  expect_allowed "${ac}" "${desc}" "k create --dry-run=server -f \$M/${f}" "$@"
}

# denied_three_ways <label> <rule IDs> <case> <merge patch> <pattern ...>: the same change denied by the webhook on
# create (raw POST) and on update (raw PUT of T2), then as a user sees it on create, on a merge patch of T2 and on
# a server-side apply of T2's manifest (webhooks 25). All dry-run.
denied_three_ways() {
  local ac="$1" rules="$2" desc="$3" p="$4" f
  f="$(next_doc)"
  shift 4
  doc "${f}-create.json" "$(probe "${p}")"
  doc "${f}-ssa.json" "$(merge_doc "${T2_DOC}" "${p}")"
  USER_VIEW="k create --dry-run=server -f \$M/${f}-create.json" deny_create "${ac}" tenant "${rules}" "${desc}, on create" tenants "${f}-create.json" "$@"
  deny_update "${ac}" tenant "${rules}" "${desc}, on a merge patch of ${T2}" tenants "${T2}" ". * ${p}" \
    "k patch tenant ${T2} --type=merge --dry-run=server -p '${p}'" "$@"
  user_view "${ac}" "${desc}, on a server-side apply of ${T2}" "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f \$M/${f}-ssa.json" Tenant "$@"
}

tenant_settled() { tenant_json "$1" | jq -e '.status.observedGeneration==.metadata.generation' >/dev/null; }
tenant_gen() { k get tenant "$1" -o jsonpath='{.metadata.generation}'; }
tenant_jq() { tenant_json "$1" | jq -e --arg host "$2" --arg sub "$3" --arg msg "$4" "$5" >/dev/null; }
is_holder() { tenant_jq "$1" "$2.${ROOT_DOMAIN}" "" "" "${JQ_HOLDER}"; }
is_loser() { tenant_jq "$1" "" "$2" "$(m_conflict "$2" "$3")" "${JQ_LOSER}"; }

print_conditions() { # print_conditions <tenant>: type | status | reason, plus phase and url; no values of the spec
  tenant_json "$1" | jq -r '"phase=\(.status.phase // "-") url=\(.status.url // "") generation=\(.metadata.generation) observedGeneration=\(.status.observedGeneration // "-")",
    (.status.conditions[]?|"  \(.type) | \(.status) | \(.reason) | \(.message)")' | redact_pii | tee -a "${EV}"
}

minimal_features() {
  k get serviceblueprints -o json | jq -c '[.items[]|select(.spec.defaultEnablement=="optOut" and (.metadata.name|startswith("e2e-")|not))|
    {key:.metadata.name,value:{enabled:false}}]|from_entries'
}

# create_tenant <label> <name> <subdomain> [jq filter]: a real server-side apply that must be accepted.
create_tenant() {
  local ac="$1" n="$2"
  doc "${n}.json" "$(tenant_new "$2" "$3" "${4:-.}")"
  expect_allowed "${ac}" "create Tenant ${n}" "k apply --server-side --field-manager=tlm-e2e -f \$M/${n}.json"
}

# release_held_tenants: removes our dummy finalizer from every e2e Tenant that still has it (an earlier run that
# stopped mid-outage), so nothing of ours is left stuck in deletion.
# Only HOLD_FINALIZER goes: the operator's tlm.quantaspace.com/cleanup is on every Tenant too, and
# removing it would skip the cleanup.
release_held_tenants() {
  local j n
  j="$(k get tenants -l "${E2E_LABEL}=true" -o json 2>/dev/null)"
  for n in $(jq -r --arg f "${HOLD_FINALIZER}" '.items[]|select((.metadata.finalizers // [])|index($f))|.metadata.name' <<<"${j}"); do
    k patch tenant "${n}" --type=json -p "$(finalizer_remove_patch "$(jq -c --arg n "${n}" '.items[]|select(.metadata.name==$n)' <<<"${j}")" "${HOLD_FINALIZER}")" >&2 || true
  done
}

# finalizer_remove_patch <object JSON> <finalizer>: a JSON patch that removes only that finalizer, with a test on its
# index so a concurrent change of the list fails the patch instead of removing another finalizer. Nothing when the
# object does not carry it.
finalizer_remove_patch() {
  jq -c --arg f "$2" '((.metadata.finalizers // [])|index($f)) as $i | if $i == null then empty else
    [{op:"test",path:"/metadata/finalizers/\($i)",value:$f},{op:"remove",path:"/metadata/finalizers/\($i)"}] end' <<<"$1" 2>/dev/null
}

# delete_e2e_tenants: deletes every Tenant with the e2e label and waits for their namespaces and the Tenants to go.
delete_e2e_tenants() {
  local names n
  release_held_tenants
  names="$(k get tenants -l "${E2E_LABEL}=true" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)"
  [[ -n "${names}" ]] || return 0
  cmd "k delete tenants -l ${E2E_LABEL}=true --wait=false"
  for n in ${names}; do
    wait_until 300 "namespace tenant-${n} gone" bash -c "! kubectl --context ${CONTEXT} get namespace tenant-${n} >/dev/null 2>&1"
    wait_until 60 "Tenant ${n} gone" tenant_absent "${n}"   # our finalizer goes after the namespace: a recreate must wait
  done
}

webhook_answers() { # a raw dry-run of a Tenant whose only fault is an unknown key gets the webhook's Status
  local st
  # The probe document is written by the webhooks group's setup; a bootstrap-only run (webhooks 56) comes here without it.
  [[ -s "${M}/probe-unknown.json" ]] || doc probe-unknown.json "$(tenant_new e2e-webhook-probe e2e-webhook-probe '.spec.features={"e2e-webhook-probe-unknown":{"enabled":true}}')"
  kubectl --context "${CONTEXT}" --request-timeout=30s create --raw '/apis/tlm.quantaspace.com/v1alpha1/tenants?dryRun=All' \
    -f "${M}/probe-unknown.json" -v=9 >"${TMP}/wa.out" 2>"${TMP}/wa.err"
  st="$(status_json "${TMP}/wa.out" "${TMP}/wa.err")"
  rm -f "${TMP}/wa.out" "${TMP}/wa.err"
  status_by_webhook "${st}" "${WH_TENANT}" && causes_match "${st}" exact "$(m_unknown e2e-webhook-probe-unknown)"
}

# remove_webhook: saves the validating webhook configuration, then deletes it. restore_webhook (and the EXIT trap,
# through wh_cleanup) creates it again from the saved copy, caBundle included.
remove_webhook() {
  quiet "k get validatingwebhookconfiguration ${WH_CONFIG} -o json | jq 'del(.metadata.resourceVersion,.metadata.uid,.metadata.creationTimestamp,.metadata.generation,.metadata.managedFields)' >\"\${WEBHOOK_BACKUP}\"" &&
    jq -e '.webhooks|length==2' "${WEBHOOK_BACKUP}" >/dev/null || { note "  could not save ${WH_CONFIG}; not removing it"; return 1; }
  WEBHOOK_REMOVED=1
  note "  saved ${WH_CONFIG}; the EXIT trap restores it if this run stops before restore_webhook"
  cmd "k delete validatingwebhookconfiguration ${WH_CONFIG}"
}

restore_webhook() {
  [[ "${WEBHOOK_REMOVED}" -eq 1 ]] || return 0
  cmd "k create -f \"\${WEBHOOK_BACKUP}\"" || return 1
  WEBHOOK_REMOVED=0
  wait_until 60 "the Tenant webhook to answer again" webhook_answers
}

# start_route_watch <base>: a raw "kubectl get httproute -A -w" log in <base>.watch and a timestamped sample of
# every route's hostnames each second in <base>.samples. stop_route_watch ends both and waits for them.
start_route_watch() {
  : >"$1.samples"
  touch "${TMP}/routewatch.on"
  bg_kubectl "$1.watch" get httproutes.gateway.networking.k8s.io -A -w --output-watch-events -o wide
  WATCH_PID="${BG_PID}"
  (
    while [[ -e "${TMP}/routewatch.on" ]]; do
      ts="$(date -u +%s)"
      k get httproutes.gateway.networking.k8s.io -A -o json 2>/dev/null |
        jq -r --arg ts "${ts}" '.items[]|"\($ts) \(.metadata.namespace) \(.metadata.name) \((.spec.hostnames // [])|join(","))"'
      echo "${ts} --"
      sleep 1
    done >>"$1.samples"
  ) &
  SAMPLER_PID=$!
}

stop_route_watch() {
  rm -f "${TMP}/routewatch.on"
  [[ -n "${SAMPLER_PID}" ]] && wait "${SAMPLER_PID}" 2>/dev/null
  stop_bg "${WATCH_PID}"
  SAMPLER_PID="" WATCH_PID=""
}

# served_cert <pem out> [CA file] [pod]: the certificate the webhook serves, through a short port-forward to the
# Service, which picks one pod, or to that pod. With a CA file it also sets VERIFY to openssl's verdict for that CA and the Service DNS name.
VERIFY=""
served_cert() {
  local port=$((20000 + RANDOM % 20000)) i dns="${WH_SERVICE}.${OP_NS}.svc" target=("svc/${WH_SERVICE}" 443)
  [[ -z "${3:-}" ]] || target=("pod/$3" webhook)
  : >"$1"
  bg_kubectl "${TMP}/pf.log" -n "${OP_NS}" port-forward "${target[0]}" "${port}:${target[1]}"
  PF_PID="${BG_PID}"
  for i in $(seq 50); do grep -q Forwarding "${TMP}/pf.log" 2>/dev/null && break; sleep 0.2; done
  openssl s_client -connect "127.0.0.1:${port}" -servername "${dns}" </dev/null 2>/dev/null | openssl x509 >"$1" 2>/dev/null
  if [[ -n "${2:-}" ]]; then
    VERIFY="$(openssl s_client -connect "127.0.0.1:${port}" -servername "${dns}" -CAfile "$2" -verify_hostname "${dns}" \
      -verify_return_error </dev/null 2>&1 | grep -m1 'Verify return code')"
  fi
  stop_bg "${PF_PID}"
  PF_PID=""
  [[ -s "$1" ]]
}

serial_of() { openssl x509 -noout -serial -in "$1" 2>/dev/null | cut -d= -f2; }

secret_cert_serial() { # the serving Secret's public tls.crt
  k -n "${OP_NS}" get secret "${WH_TLS_SECRET}" -o 'jsonpath={.data.tls\.crt}' | base64 -d | openssl x509 -noout -serial 2>/dev/null | cut -d= -f2
}

prom_denials() {
  promq "sum by (kind, rule) (tlm_webhook_denials_total{namespace=\"${OP_NS}\"})" |
    jq -r '.data.result[]|"\(.metric.kind)/\(.metric.rule) \(.value[1])"' | sort
}
prom_admissions() {
  promq "sum by (kind, allowed) (tlm_webhook_admission_total{namespace=\"${OP_NS}\"})" |
    jq -r '.data.result[]|"\(.metric.kind)/\(.metric.allowed) \(.value[1])"' | sort
}
# op_scraped_after <epoch>: every operator pod's scrape target has a sample that started after epoch + 1 (whole seconds
# rounded down, as in scraped_after), so a scrape already running when the request ended never counts.
op_scraped_after() {
  local v
  v="$(promq "min(timestamp(up{namespace=\"${OP_NS}\",job=\"${WH_METRICS_JOB}\"}))" | jq -r '.data.result[0].value[1] // 0')"
  awk -v v="${v}" -v t="$1" 'BEGIN { exit !(v > t + 1) }'
}
value_of() { awk -v k="$1" '$1 == k { print $2; f = 1 } END { if (!f) print 0 }' <<<"$2"; }

# login_count <tenant> <epoch>: the tenant auth's /login counter at route_want's code (400 for our body-less POST),
# read only once Prometheus has scraped every Ready pod of tenant-<tenant> after <epoch> (scraped_after). Without
# that scrape within PROM_FRESH_S it prints nothing and fails. After the scrape, an absent series is a counter at 0:
# the service creates the series at its first such answer. Before it, absent means "no sample in the last 5 minutes"
# (Prometheus' lookback), which a stalled Prometheus answers for a counter at 12: traffic 50 once read 0, then 15.
login_count() {
  local q="sum(http_requests_total{namespace=\"tenant-$1\",tenant=\"$1\",route=\"/login\",code=\"$(route_code POST /login auth)\"})"
  wait_until "${PROM_FRESH_S}" "a scrape of tenant-$1" scraped_after "tenant-$1" "$2" >&2 || return 1
  printf '$ %s\n' "promq '${q}' | jq -er '.data.result[0].value[1] // \"0\"'" >>"${EV}"
  promq "${q}" | jq -er '.data.result[0].value[1] // "0"'
}
PROM_FRESH_S=120

# ---------------------------------------------------------------------------------------------------
# Group webhooks

group_webhooks() {
  WEBHOOK_GROUPS_RAN=1
  mkdir -p "${M}"
  wh_config || return 1
  wh_defaulting
  wh_tenants
  wh_catalog
  wh_blueprints
  wh_shipped
  wh_metrics
  wh_renewal
  wh_outage
  wh_teardown
  return 0
}

wh_setup_common() {
  T2_DOC="$(yaml2json "${E2E}/tenant-bravo.yaml")"
  PROBE_BASE="$(jq -c --argjson a "${FIXTURE_ADMIN}" --arg l "${E2E_LABEL}" \
    '.metadata={name:"e2e-probe",labels:{($l):"true"}}|.spec.subdomain="e2e-probe"|.spec.displayName="e2e probe"|.spec.admin=$a' <<<"${T2_DOC}")"
  note "## pre-clean: e2e Tenants, test blueprints and the test CRD left by an earlier run"
  delete_e2e_tenants
  cmd "k delete serviceblueprints -l ${E2E_LABEL}=true --ignore-not-found"
  cmd "k delete -f hack/e2e/e2e-gadget-crd.yaml --ignore-not-found"
  MINIMAL_FEATURES="$(minimal_features)"
  note "  minimal Tenants disable: $(jq -r 'keys|join(" ")' <<<"${MINIMAL_FEATURES}")"
}

wh_config() {
  ev_open 55-webhook-config.txt "Webhook configuration, Service, certificates, RBAC and latency (webhooks 26 to 28 config, 45, 46, 48, 49, 55)"
  ensure_ready "${T1}" "${T2}" || { check "setup" "both Tenants Ready" 1; return 1; }
  wh_setup_common
  doc probe-unknown.json "$(tenant_new e2e-webhook-probe e2e-webhook-probe '.spec.features={"e2e-webhook-probe-unknown":{"enabled":true}}')"
  METRICS_PODS="$(operator_instances)"
  METRICS_BEFORE_DENIALS="$(prom_denials)"
  METRICS_BEFORE_ADMISSIONS="$(prom_admissions)"
  note "  metrics baseline taken from ${METRICS_PODS} (see 62-webhook-metrics.txt)"
  local vwc ok w path res svc eps

  note "## webhooks 45: TLM registers no mutating webhook"
  try "k get mutatingwebhookconfigurations -o jsonpath='{range .items[*]}{.metadata.name} {range .webhooks[*]}{.clientConfig.service.namespace}/{.clientConfig.service.name} {end}{\"\\n\"}{end}'"
  [[ "${RC}" -eq 0 ]] && ! grep -qE "(^| )tlm|${OP_NS}/" <<<"${OUT}"
  check "webhooks 45" "no MutatingWebhookConfiguration is TLM's (none named tlm-*, none pointing into ${OP_NS})" $?

  note "## webhooks 45, 48, 49, 26 to 28: the validating webhook configuration (caBundle shown as its length)"
  printf '$ %s\n' "k get validatingwebhookconfiguration ${WH_CONFIG} -o json | jq '${JQ_VWC_PRINT}'" >>"${EV}"
  vwc="$(k get validatingwebhookconfiguration "${WH_CONFIG}" -o json 2>&1)"
  jq "${JQ_VWC_PRINT}" <<<"${vwc}" 2>&1 | tee -a "${EV}" >/dev/null
  jq -e '.webhooks|length==2' <<<"${vwc}" >/dev/null 2>&1
  check "webhooks 45" "${WH_CONFIG} holds exactly two webhooks" $?
  for w in "${WH_TENANT} ${WH_TENANT_PATH} tenants" "${WH_BLUEPRINT} ${WH_BLUEPRINT_PATH} serviceblueprints"; do
    read -r w path res <<<"${w}"
    jq -e --arg name "${w}" --arg path "${path}" --arg res "${res}" --arg svc "${WH_SERVICE}" --arg ns "${OP_NS}" \
      "${JQ_WEBHOOK_SHAPE}" <<<"${vwc}" >/dev/null 2>&1
    check "webhooks 45" "${w}: Service ${OP_NS}/${WH_SERVICE}:443${path}; resources [${res}] only (no status, webhooks 27); CREATE and UPDATE only (no DELETE, webhooks 28); failurePolicy Fail (webhooks 48); sideEffects None (webhooks 26); timeoutSeconds <= 10 (webhooks 49); admissionReviewVersions [v1]; matchPolicy Equivalent; no objectSelector; caBundle set" $?
  done

  note "## webhooks 28: the matchConditions rule (objects being deleted skip both webhooks)"
  try "k get validatingwebhookconfiguration ${WH_CONFIG} -o jsonpath='{range .webhooks[*]}{.name}: {.matchConditions}{\"\\n\"}{end}'"
  jq -e "${JQ_SKIPS_DELETING}" <<<"${vwc}" >/dev/null 2>&1
  check "webhooks 28" "both webhooks have a matchCondition !has(object.metadata.deletionTimestamp), so an object being deleted skips them" $? \
    "$(jq -c '[.webhooks[]?|{name, matchConditions}]' <<<"${vwc}" 2>/dev/null)"

  note "## webhooks 45: the Service and its endpoints"
  try "k -n ${OP_NS} get service ${WH_SERVICE} -o jsonpath='{.spec.selector} {range .spec.ports[*]}{.name}:{.port}->{.targetPort} {end}'"
  svc="$(k -n "${OP_NS}" get service "${WH_SERVICE}" -o json 2>/dev/null)"
  jq -e '.spec.selector["app.kubernetes.io/name"]=="tlm-tenant-operator" and
    ([.spec.ports[]|select(.name=="webhook" and .port==443 and (.targetPort=="webhook" or .targetPort==9443))]|length==1) and
    ([.spec.ports[]|select(.name=="metrics" and .port==8443)]|length==1)' <<<"${svc}" >/dev/null 2>&1
  check "webhooks 45" "Service ${WH_SERVICE}: selector app.kubernetes.io/name=tlm-tenant-operator, webhook 443 -> 9443, metrics 8443" $?
  eps="$(k -n "${OP_NS}" get endpointslices -l "kubernetes.io/service-name=${WH_SERVICE}" -o json 2>/dev/null)"
  printf '$ %s\n' "k -n ${OP_NS} get endpointslices -l kubernetes.io/service-name=${WH_SERVICE} -o json | jq '[.items[].endpoints[]?|select(.conditions.ready)]|length'" >>"${EV}"
  jq -e '[.items[].endpoints[]?|select(.conditions.ready)]|length>0' <<<"${eps}" | tee -a "${EV}" >/dev/null
  check "webhooks 45" "Service ${WH_SERVICE} has a ready endpoint" "${PIPESTATUS[0]}"

  note "## webhooks 46: cert-manager objects and the injected bundle"
  try "k -n ${OP_NS} get issuers,certificates -o wide"
  k -n "${OP_NS}" get certificate "${WH_CA_CERT}" "${WH_SERVING_CERT}" -o json 2>/dev/null |
    jq -e --arg ca "${WH_CA_CERT}" --arg s "${WH_SERVING_CERT}" --arg sec "${WH_TLS_SECRET}" --arg d1 "${WH_SERVICE}.${OP_NS}.svc" \
      --arg d2 "${WH_SERVICE}.${OP_NS}.svc.cluster.local" '
      (.items|length==2) and (.items|all([.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1)) and
      ([.items[]|select(.metadata.name==$ca)][0].spec.isCA==true) and
      ([.items[]|select(.metadata.name==$s)][0].spec|(.dnsNames|sort)==([$d1,$d2]|sort) and .secretName==$sec and .issuerRef.name==$ca and ((.issuerRef.kind // "Issuer")=="Issuer"))' >/dev/null
  check "webhooks 46" "Certificates ${WH_CA_CERT} (isCA) and ${WH_SERVING_CERT} (Secret ${WH_TLS_SECRET}, issuer ${WH_CA_CERT}, both Service DNS names) are Ready" $?
  local b1 b2 cah
  b1="$(jq -r --arg n "${WH_TENANT}" '.webhooks[]|select(.name==$n)|.clientConfig.caBundle // ""' <<<"${vwc}" 2>/dev/null | base64 -d 2>/dev/null | sha256sum | cut -d' ' -f1)"
  b2="$(jq -r --arg n "${WH_BLUEPRINT}" '.webhooks[]|select(.name==$n)|.clientConfig.caBundle // ""' <<<"${vwc}" 2>/dev/null | base64 -d 2>/dev/null | sha256sum | cut -d' ' -f1)"
  cah="$(quiet "k -n ${OP_NS} get secret ${WH_TLS_SECRET} -o 'jsonpath={.data.ca\\.crt}' | base64 -d | sha256sum | cut -d' ' -f1")"
  note "  sha256(caBundle ${WH_TENANT}) = ${b1}; sha256(caBundle ${WH_BLUEPRINT}) = ${b2}; sha256(${WH_TLS_SECRET} ca.crt) = ${cah}"
  [[ -n "${cah}" && "${b1}" == "${cah}" && "${b2}" == "${cah}" ]]
  check "webhooks 46" "both caBundles equal the webhook CA (${WH_TLS_SECRET} ca.crt, public key only)" $?
  try "git -C ${ROOT} grep -nE --untracked -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' | cut -d: -f1,2; git -C ${NEXUS_DIR} grep -nE --untracked -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' | cut -d: -f1,2"
  [[ -z "$(grep -vE '^\$ ' <<<"${OUT}")" ]]
  check "webhooks 46" "no PEM private key is in either repository (file:line only; the dashes keep the scripts' own patterns out)" $?

  note "## webhooks 49: 20 timed dry-runs of a Tenant only the webhook denies"
  local i s ms slow=0 times=() denied_all=0
  note "  Who denies this Tenant, from the API server's Status (only the webhook knows the catalog):"
  deny_create "webhooks 49" tenant T-feature-unknown "the probe Tenant (feature e2e-webhook-probe-unknown)" tenants probe-unknown.json "$(m_unknown e2e-webhook-probe-unknown)"
  printf '$ %s\n' "for i in \$(seq 20); do k create --dry-run=server -f \$M/probe-unknown.json; done   # each timed in ms" >>"${EV}"
  for i in $(seq 20); do
    s="$(date +%s%N)"
    OUT="$(k create --dry-run=server -f "${M}/probe-unknown.json" 2>&1)"
    ms=$((($(date +%s%N) - s) / 1000000))
    times+=("${ms}")
    if [[ "${OUT}" == *"$(m_unknown e2e-webhook-probe-unknown)"* ]] && user_view_ok "${OUT}" Tenant; then
      DENIED_REQ[Tenant]=$((${DENIED_REQ[Tenant]:-0} + 1)); DENIED[Tenant/T-feature-unknown]=$((${DENIED[Tenant/T-feature-unknown]:-0} + 1))
    else denied_all=1; fi
    [[ "${ms}" -lt 1000 ]] || slow=1
  done
  note "  ms: ${times[*]}"
  note "  last answer: $(redact_pii <<<"${OUT}")"
  [[ "${denied_all}" -eq 0 ]]
  check "webhooks 49" "all 20 dry-runs were refused with the webhook's cause for the unknown key" $?
  [[ "${slow}" -eq 0 ]]
  check "webhooks 49" "every one answered in under 1000 ms, kubectl start-up included" $? "${times[*]}"

  note "## webhooks 55: the tenant operator's ClusterRole, and its Role in ${OP_NS}"
  local role
  try "k get clusterrole tlm-tenant-operator -o yaml"
  role="$(k get clusterrole tlm-tenant-operator -o json 2>/dev/null)"
  rbac_clean "${role}"
  check "webhooks 55" "the role grants nothing on Secrets, Certificates, Issuers or webhook configurations" $?
  try "k -n ${OP_NS} get role tlm-tenant-operator -o yaml"
  rbac_clean "$(k -n "${OP_NS}" get role tlm-tenant-operator -o json 2>/dev/null)"
  check "webhooks 55" "nor does its Role in ${OP_NS}" $?
  return 0
}

wh_defaulting() {
  ev_open 56-defaulting.txt "Defaulting through the schema: plan free only when unset (webhooks 7 to 10, 21)"
  local f out inmeta outmeta rv1 rv2 g1 g2
  note "## webhooks 7, 9: deploy/samples/tenant-free.yaml, renamed e2e-default (acme exists, and the subdomain acme is taken)"
  doc default-free.json "$(yaml2json "${ROOT}/deploy/samples/tenant-free.yaml" | jq -c --argjson a "${FIXTURE_ADMIN}" --arg l "${E2E_LABEL}" \
    '.metadata.name="e2e-default"|.metadata.labels={($l):"true"}|.spec.subdomain="e2e-default"|.spec.admin=$a')"
  printf '$ %s\n' "k create --dry-run=server -o json -f \$M/default-free.json > \$M/default-free.out.json" >>"${EV}"
  k create --dry-run=server -o json -f "${M}/default-free.json" >"${M}/default-free.out.json" 2>"${M}/err"
  redact_pii <"${M}/err" | tee -a "${EV}"
  jq -e '.spec.plan=="free"' "${M}/default-free.out.json" >/dev/null 2>&1
  check "webhooks 7" "a Tenant without spec.plan comes back from a server dry-run with plan free" $? "$(jq -r '.spec.plan // "unset"' "${M}/default-free.out.json" 2>/dev/null)"
  note "\$ diff <(jq -S '.spec' input) <(jq -S '.spec' dry-run output)   # admin redacted on both sides"
  diff <(jq -S "${JQ_REDACT}|.spec" "${M}/default-free.json") <(jq -S "${JQ_REDACT}|.spec" "${M}/default-free.out.json" 2>/dev/null) | tee -a "${EV}"
  jq -en --slurpfile i "${M}/default-free.json" --slurpfile o "${M}/default-free.out.json" '$o[0].spec==($i[0].spec + {plan:"free"})' >/dev/null 2>&1
  check "webhooks 9" "defaulting adds spec.plan and changes nothing else in the spec (admin compared, not printed)" $?
  inmeta="$(jq -c '.metadata|keys' "${M}/default-free.json")"
  outmeta="$(jq -c '.metadata|keys' "${M}/default-free.out.json" 2>/dev/null)"
  note "  metadata keys in: ${inmeta}; out: ${outmeta}"
  jq -en --slurpfile i "${M}/default-free.json" --slurpfile o "${M}/default-free.out.json" '
    ($o[0].metadata|keys - ($i[0].metadata|keys)) - ["uid","creationTimestamp","generation","managedFields","resourceVersion"] == [] and
    ($o[0].metadata.labels // {})==($i[0].metadata.labels // {}) and ($o[0].metadata.annotations // {})==($i[0].metadata.annotations // {})' >/dev/null 2>&1
  check "webhooks 9" "metadata gains only server-set fields; labels and annotations unchanged" $?

  note "## webhooks 8: a given plan stays"
  if k get tenant example >/dev/null 2>&1; then
    check "webhooks 8" "deploy/samples/tenant-subscription.yaml (Tenant example) is not stored, so a dry-run create can run" 1
  else
    printf '$ %s\n' "k create --dry-run=server -o json -f deploy/samples/tenant-subscription.yaml | jq '{plan: .spec.plan, video: .spec.features[\"video-calls\"].parameters}'" >>"${EV}"
    out="$(k create --dry-run=server -o json -f "${ROOT}/deploy/samples/tenant-subscription.yaml" 2>&1)"
    jq -c '{plan: .spec.plan, video: .spec.features["video-calls"].parameters}' <<<"${out}" 2>&1 | redact_pii | tee -a "${EV}"
    jq -e '.spec.plan=="subscription"' <<<"${out}" >/dev/null 2>&1
    check "webhooks 8" "tenant-subscription.yaml keeps plan subscription" $?
  fi
  f="$(next_doc).json"
  doc "${f}" "$(jq -c '.spec.plan="free"' "${M}/default-free.json")"
  printf '$ %s\n' "k create --dry-run=server -o jsonpath='{.spec.plan}' -f \$M/${f}" >>"${EV}"
  out="$(k create --dry-run=server -o jsonpath='{.spec.plan}' -f "${M}/${f}" 2>&1)"
  note "  ${out}"
  [[ "${out}" == free ]]
  check "webhooks 8" "a Tenant created with plan free stays free" $?

  note "## webhooks 9, 21: video-calls enabled with no parameters; no parameter default is written into the Tenant"
  f="$(next_doc).json"
  doc "${f}" "$(probe '{"spec":{"features":{"video-calls":{"enabled":true}}}}')"
  printf '$ %s\n' "k create --dry-run=server -o json -f \$M/${f} | jq -c '.spec.features[\"video-calls\"]'" >>"${EV}"
  out="$(k create --dry-run=server -o json -f "${M}/${f}" 2>&1)"
  jq -c '.spec.features["video-calls"]' <<<"${out}" 2>&1 | redact_pii | tee -a "${EV}"
  jq -e '.spec.features["video-calls"]=={"enabled":true}' <<<"${out}" >/dev/null 2>&1
  check "webhooks 21" "accepted with every parameter omitted, and the dry-run result has no parameters" $?
  note "  The VideoService side of webhooks 9 (maxParticipants 50 from the operator) is in 65-subdomain-conflict.txt (Tenant ${CA_T})."

  note "## webhooks 7, 10: a real server-side apply of minimal Tenant ${H} without a plan, then the same apply again"
  create_tenant "webhooks 7" "${H}" "${H}" '.spec.features=$min'
  try "k get tenant ${H} -o jsonpath='{.spec.plan}'"
  [[ "${OUT}" == free ]]
  check "webhooks 7" "stored Tenant ${H} has plan free" $?
  wait_until 300 "Tenant ${H} settled" tenant_settled "${H}"
  sleep 5
  read -r g1 rv1 < <(k get tenant "${H}" -o jsonpath='{.metadata.generation} {.metadata.resourceVersion}')
  note "  before the second apply: generation ${g1} resourceVersion ${rv1}"
  try "k apply --server-side --field-manager=tlm-e2e -f \$M/${H}.json -o jsonpath='{.metadata.generation} {.metadata.resourceVersion}'"
  read -r g2 rv2 <<<"${OUT}"
  [[ "${RC}" -eq 0 && "${g1}" == "${g2}" && "${rv1}" == "${rv2}" ]]
  check "webhooks 10" "the second identical apply leaves generation and resourceVersion unchanged" $? "${g1}/${rv1} -> ${g2}/${rv2}"
}

wh_tenants() {
  ev_open 57-tenant-validation.txt "Tenant validation through the webhook and the schema (webhooks 6, 11 to 26, 29)"
  local g out p f
  note "## setup: the test blueprints, and the stored Tenants ${HS} and ${HL}"
  cmd "k apply --server-side --field-manager=tlm-e2e -f hack/e2e/blueprint-subscription-only.yaml -f hack/e2e/blueprint-tenant-selector.yaml"
  create_tenant "webhooks 14" "${HS}" "${HS}" '.spec.plan="subscription"|.spec.features=($min + {"e2e-subscription-only":{"enabled":true}})'
  create_tenant "webhooks 15" "${HL}" "${HL}" '.metadata.labels["'"${SEL_LABEL}"'"]="true"|.spec.features=($min + {"e2e-selected":{"enabled":true}})'

  note "## webhooks 11: Tenant names (schema rule T-name)"
  p="$(tenant_new "$(printf 'e2e-name-%048d' 0)" e2e-n57)"
  doc n57.json "${p}"
  deny_create "webhooks 11" schema - "a 57-character name" tenants "n57.json" "${M_TNAME}"
  doc n56.json "$(tenant_new "$(printf 'e2e-name-%047d' 0)" e2e-n56)"
  expect_allowed "webhooks 11" "a 56-character name" "k create --dry-run=server -f \$M/n56.json"
  doc ndot.json "$(tenant_new acme.corp e2e-ndot)"
  deny_create "webhooks 11" schema - "the name acme.corp (a dot)" tenants "ndot.json" "${M_TNAME}"

  note "## webhooks 12: admin email (rule T-email). Cases are named, not printed; the recorded manifests redact the address."
  local c label email
  for c in "plain|admin@example.com" "dots and plus in the local part, a subdomain|first.last+ops@mail.example.com"; do
    label="${c%%|*}" email="${c#*|}"
    allowed_create "webhooks 12" "email: ${label}" "$(jq -cn --arg e "${email}" '{spec:{admin:{email:$e}}}')"
  done
  for c in "two dots in a row in the domain|admin@example..com" "local part starts with a dot|.admin@example.com" \
    "local part ends with a dot|admin.@example.com" "two dots in a row in the local part|a..b@example.com" \
    "quoted local part|\"ab\"@example.com" "domain label starts with a hyphen|a@-x.example.com" "address literal|a@[1.2.3.4]"; do
    label="${c%%|*}" email="${c#*|}"
    denied_create "webhooks 12" T-email "email: ${label}" "$(jq -cn --arg e "${email}" '{spec:{admin:{email:$e}}}')" "${M_EMAIL}"
  done

  note "## webhooks 13: feature keys (rule T-feature-unknown)"
  local key
  for key in chat-bots crossTenantCommunication video.calls Video-Calls; do
    denied_create "webhooks 13" T-feature-unknown "features.${key}" "$(jq -cn --arg k "${key}" '{spec:{features:{($k):{enabled:true}}}}')" "$(m_unknown "${key}")"
  done
  allowed_create "webhooks 13" "features.video-calls" '{"spec":{"features":{"video-calls":{"enabled":true}}}}'

  note "## webhooks 14: plan eligibility (rule T-feature-plan), e2e-subscription-only applied"
  denied_create "webhooks 14" T-feature-plan "free with e2e-subscription-only enabled: true" '{"spec":{"features":{"e2e-subscription-only":{"enabled":true}}}}' \
    "$(m_plan e2e-subscription-only free subscription .enabled)"
  allowed_create "webhooks 14" "free with e2e-subscription-only enabled: false" '{"spec":{"features":{"e2e-subscription-only":{"enabled":false}}}}'
  denied_create "webhooks 14" "T-feature-plan T-param-none" "free with e2e-subscription-only parameters only (optOut, so enabled)" \
    '{"spec":{"features":{"e2e-subscription-only":{"parameters":{"x":1}}}}}' "$(m_plan e2e-subscription-only free subscription '')" \
    'spec.features[e2e-subscription-only].parameters: Forbidden: ServiceBlueprint e2e-subscription-only declares no parameters'
  allowed_create "webhooks 14" "subscription with e2e-subscription-only enabled: true" '{"spec":{"plan":"subscription","features":{"e2e-subscription-only":{"enabled":true}}}}'

  note "## webhooks 15: tenantSelector (rule T-feature-selector), e2e-selected applied"
  denied_create "webhooks 15" T-feature-selector "no label, e2e-selected enabled: true" '{"spec":{"features":{"e2e-selected":{"enabled":true}}}}' \
    "$(m_selector e2e-selected "${SEL_STRING}" .enabled)"
  allowed_create "webhooks 15" "label ${SEL_STRING}, e2e-selected enabled: true" \
    "$(jq -cn --arg l "${SEL_LABEL}" '{metadata:{labels:{($l):"true"}},spec:{features:{"e2e-selected":{enabled:true}}}}')"
  allowed_create "webhooks 15" "no label, e2e-selected enabled: false" '{"spec":{"features":{"e2e-selected":{"enabled":false}}}}'

  note "## webhooks 16: a plan change is revalidated (stored Tenant ${HS})"
  g="$(tenant_gen "${HS}")"
  deny_update "webhooks 16" tenant T-feature-plan "patch ${HS} to plan free" tenants "${HS}" '.spec.plan="free"' "k patch tenant ${HS} --type=merge -p '{\"spec\":{\"plan\":\"free\"}}'" \
    "$(m_plan e2e-subscription-only free subscription .enabled)"
  deny_update "webhooks 16" tenant T-feature-plan "remove spec.plan from ${HS} (defaults to free)" tenants "${HS}" 'del(.spec.plan)' "k patch tenant ${HS} --type=json -p '[{\"op\":\"remove\",\"path\":\"/spec/plan\"}]'" \
    "$(m_plan e2e-subscription-only free subscription .enabled)"
  try "k get tenant ${HS} -o jsonpath='{.spec.plan} {.metadata.generation}'"
  [[ "${OUT}" == "subscription ${g}" ]]
  check "webhooks 16" "${HS} keeps plan subscription and generation ${g}" $? "${OUT}"

  note "## webhooks 17, 29: a label change is revalidated (stored Tenant ${HL}); an unrelated annotation is not refused"
  deny_update "webhooks 17" tenant T-feature-selector "remove label ${SEL_LABEL} from ${HL}" tenants "${HL}" "del(.metadata.labels[\"${SEL_LABEL}\"])" "k label tenant ${HL} ${SEL_LABEL}-" \
    "$(m_selector e2e-selected "${SEL_STRING}" .enabled)"
  try "k get tenant ${HL} -o jsonpath='{.metadata.labels}'"
  [[ "${OUT}" == *"\"${SEL_LABEL}\":\"true\""* ]]
  check "webhooks 17" "${HL} keeps the label" $?
  expect_allowed "webhooks 29" "an unrelated annotation on valid Tenant ${H}" "k annotate tenant ${H} e2e.tlm.quantaspace.com/note=webhooks --overwrite"

  note "## webhooks 18: dependencies in the default catalog (rule T-dependency)"
  denied_create "webhooks 18" T-dependency "auth disabled" '{"spec":{"features":{"auth":{"enabled":false}}}}' \
    "$(m_dep_disabled auth 'messaging, notification, realtime-gateway, workspace')"
  denied_create "webhooks 18" T-dependency "auth disabled with video-calls enabled" '{"spec":{"features":{"auth":{"enabled":false},"video-calls":{"enabled":true}}}}' \
    "$(m_dep_disabled auth 'messaging, notification, realtime-gateway, video-calls, workspace')"
  denied_create "webhooks 18" T-dependency "postgres disabled" '{"spec":{"features":{"postgres":{"enabled":false}}}}' \
    "$(m_dep_disabled postgres 'auth, messaging, workspace')"
  denied_create "webhooks 18" T-dependency "redis disabled alone" '{"spec":{"features":{"redis":{"enabled":false}}}}' \
    "$(m_dep_disabled redis 'messaging, notification, realtime-gateway')"
  allowed_create "webhooks 18" "notification disabled (nothing depends on it)" '{"spec":{"features":{"notification":{"enabled":false}}}}'
  allowed_create "webhooks 18" "redis, messaging, notification and realtime-gateway disabled together, video-calls off" \
    '{"spec":{"features":{"redis":{"enabled":false},"messaging":{"enabled":false},"notification":{"enabled":false},"realtime-gateway":{"enabled":false}}}}'

  note "## webhooks 19: applicability changes, and dependencies that would not apply (hack/e2e/blueprint-dependency-rules.yaml)"
  cmd "k apply --server-side --field-manager=tlm-e2e -f hack/e2e/blueprint-dependency-rules.yaml"
  allowed_create "webhooks 19" "free, notification disabled (e2e-needs-notification does not apply on free)" '{"spec":{"features":{"notification":{"enabled":false}}}}'
  g="$(tenant_gen "${H}")"
  deny_update "webhooks 19" tenant T-dependency "patch ${H} (notification disabled) to plan subscription" tenants "${H}" '.spec.plan="subscription"' "k patch tenant ${H} --type=merge -p '{\"spec\":{\"plan\":\"subscription\"}}'" \
    "$(m_dep_disabled notification e2e-needs-notification)"
  deny_update "webhooks 19" tenant T-dependency "label ${H} ${NEEDS_LABEL}=true (e2e-labelled-needs-notification then applies)" tenants "${H}" ".metadata.labels[\"${NEEDS_LABEL}\"]=\"true\"" "k label tenant ${H} ${NEEDS_LABEL}=true" \
    "$(m_dep_disabled notification e2e-labelled-needs-notification)"
  try "k get tenant ${H} -o json | jq -c '{plan: .spec.plan, labels: .metadata.labels, generation: .metadata.generation}'"
  tenant_json "${H}" | jq -e --arg g "${g}" --arg l "${NEEDS_LABEL}" '.spec.plan=="free" and (.metadata.labels[$l]==null) and (.metadata.generation|tostring)==$g' >/dev/null
  check "webhooks 19" "${H} is unchanged: plan free, no ${NEEDS_LABEL} label, generation ${g}" $?
  denied_create "webhooks 19" T-dependency "(a) e2e-needs-optin enabled, its optIn dependency e2e-optin-dep not" '{"spec":{"features":{"e2e-needs-optin":{"enabled":true}}}}' \
    "$(m_dep_optin e2e-optin-dep e2e-needs-optin)"
  allowed_create "webhooks 19" "(a) both enabled" '{"spec":{"features":{"e2e-needs-optin":{"enabled":true},"e2e-optin-dep":{"enabled":true}}}}'
  denied_create "webhooks 19" T-dependency "(b) free, e2e-needs-subscription enabled (its dependency is subscription-only)" '{"spec":{"features":{"e2e-needs-subscription":{"enabled":true}}}}' \
    "$(m_dep_plan free e2e-subscription-only e2e-needs-subscription)"
  allowed_create "webhooks 19" "(b) the same on plan subscription" '{"spec":{"plan":"subscription","features":{"e2e-needs-subscription":{"enabled":true}}}}'
  denied_create "webhooks 19" T-dependency "(c) no label, e2e-needs-selected enabled (its dependency needs ${SEL_STRING})" '{"spec":{"features":{"e2e-needs-selected":{"enabled":true}}}}' \
    "$(m_dep_selector e2e-selected "${SEL_STRING}" e2e-needs-selected)"
  allowed_create "webhooks 19" "(c) the same with the label" \
    "$(jq -cn --arg l "${SEL_LABEL}" '{metadata:{labels:{($l):"true"}},spec:{features:{"e2e-needs-selected":{enabled:true}}}}')"
  cmd "k delete -f hack/e2e/blueprint-dependency-rules.yaml"

  note "## webhooks 20, 21: parameters (rules T-param-*), with deploy/samples/serviceblueprint-echo.yaml and hack/e2e/blueprint-param-types.yaml"
  if ! k get serviceblueprint echo >/dev/null 2>&1; then ECHO_CREATED=1; fi
  cmd "k apply --server-side --field-manager=tlm-e2e -f deploy/samples/serviceblueprint-echo.yaml -f hack/e2e/blueprint-param-types.yaml"
  local vp='{"spec":{"features":{"video-calls":{"enabled":true,"parameters":{"maxParticipants":%s}}}}}'
  local v
  for v in 2 500; do allowed_create "webhooks 20" "video-calls maxParticipants ${v}" "$(printf "${vp}" "${v}")"; done
  denied_create "webhooks 20" T-param-min "video-calls maxParticipants 1 (below minimum 2)" "$(printf "${vp}" 1)" \
    "$(m_param video-calls maxParticipants 'Invalid value: 1: must be greater than or equal to 2')"
  denied_create "webhooks 20" T-param-type "video-calls maxParticipants 2.5 (not an integer)" "$(printf "${vp}" 2.5)" \
    "$(m_param video-calls maxParticipants 'Invalid value: 2.5: must be an integer')"
  denied_create "webhooks 20" T-param-type "video-calls maxParticipants \"50\" (a string)" "$(printf "${vp}" '"50"')" \
    "$(m_param video-calls maxParticipants 'Invalid value: "50": must be an integer')"
  denied_create "webhooks 20" T-param-type "video-calls maxParticipants 1e20 (outside int64)" "$(printf "${vp}" 1e20)" \
    're:^spec\.features\[video-calls\]\.parameters\.maxParticipants: Invalid value: [^:]+: must be an integer$'
  note "## webhooks 20: 50.0 counts as an integer; the stored value as the API server returns it"
  f="$(next_doc).json"
  doc "${f}" "$(probe "$(printf "${vp}" 50.0)")"
  expect_allowed "webhooks 20" "video-calls maxParticipants 50.0" "k create --dry-run=server -f \$M/${f}"
  printf '$ %s\n' "k create --dry-run=server -o json -f \$M/${f} | jq '.spec.features[\"video-calls\"].parameters.maxParticipants'" >>"${EV}"
  note "  stored as: $(k create --dry-run=server -o json -f "${M}/${f}" 2>/dev/null | jq -c '.spec.features["video-calls"].parameters.maxParticipants')"
  denied_create "webhooks 20" T-param-unknown "video-calls maxParticpants (a misspelt name)" '{"spec":{"features":{"video-calls":{"enabled":true,"parameters":{"maxParticpants":10}}}}}' \
    "$(m_param video-calls maxParticpants 'Unsupported value: "maxParticpants": supported values: "maxParticipants"')"
  denied_create "webhooks 20" T-param-min "video-calls disabled, maxParticipants 1 (parameters are checked when disabled too)" \
    '{"spec":{"features":{"video-calls":{"enabled":false,"parameters":{"maxParticipants":1}}}}}' \
    "$(m_param video-calls maxParticipants 'Invalid value: 1: must be greater than or equal to 2')"
  # The user view uses kubectl create: kubectl apply drops the null client-side and sends a valid object.
  USER_VIEW="k create --dry-run=server -f \$M/d$((DOC_N + 1)).json" denied_create "webhooks 20" T-param-null "video-calls maxParticipants null" '{"spec":{"features":{"video-calls":{"enabled":true,"parameters":{"maxParticipants":null}}}}}' \
    "$(m_param video-calls maxParticipants 'Invalid value: null: must not be null')"
  local ep='{"spec":{"features":{"echo":{"enabled":true,"parameters":{"maxConnections":%s}}}}}'
  allowed_create "webhooks 20" "echo maxConnections 1000" "$(printf "${ep}" 1000)"
  denied_create "webhooks 20" T-param-max "echo maxConnections 1001 (above maximum 1000)" "$(printf "${ep}" 1001)" \
    "$(m_param echo maxConnections 'Invalid value: 1001: must be less than or equal to 1000')"
  denied_create "webhooks 20" T-param-min "echo maxConnections 0 (below minimum 1)" "$(printf "${ep}" 0)" \
    "$(m_param echo maxConnections 'Invalid value: 0: must be greater than or equal to 1')"
  local tp='{"spec":{"features":{"e2e-param-types":{"enabled":true,"parameters":{"%s":%s}}}}}'
  allowed_create "webhooks 20" "number ratio 0.5" "$(printf "${tp}" ratio 0.5)"
  denied_create "webhooks 20" T-param-max "number ratio 1.5 (above maximum 1)" "$(printf "${tp}" ratio 1.5)" \
    "$(m_param e2e-param-types ratio 'Invalid value: 1.5: must be less than or equal to 1')"
  allowed_create "webhooks 20" "string label \"x\"" "$(printf "${tp}" label '"x"')"
  denied_create "webhooks 20" T-param-type "string label 5" "$(printf "${tp}" label 5)" "$(m_param e2e-param-types label 'Invalid value: 5: must be a string')"
  allowed_create "webhooks 20" "boolean flag true" "$(printf "${tp}" flag true)"
  denied_create "webhooks 20" T-param-type "boolean flag \"true\"" "$(printf "${tp}" flag '"true"')" "$(m_param e2e-param-types flag 'Invalid value: "true": must be a boolean')"
  denied_create "webhooks 20" T-param-none "a parameter on notification, which declares none" '{"spec":{"features":{"notification":{"parameters":{"x":1}}}}}' \
    'spec.features[notification].parameters: Forbidden: ServiceBlueprint notification declares no parameters'
  allowed_create "webhooks 21" "e2e-param-types enabled with every parameter omitted" '{"spec":{"features":{"e2e-param-types":{"enabled":true}}}}'

  note "## webhooks 6: one request with several violations gets all of them"
  denied_create "webhooks 6" "T-feature-unknown T-param-min T-dependency" "unknown key, a bad parameter and a disabled dependency at once" \
    '{"spec":{"features":{"chat-bots":{"enabled":true},"video-calls":{"enabled":true,"parameters":{"maxParticipants":1}},"redis":{"enabled":false}}}}' \
    "$(m_unknown chat-bots)" "$(m_param video-calls maxParticipants 'Invalid value: 1: must be greater than or equal to 2')" \
    "$(m_dep_disabled redis 'messaging, notification, realtime-gateway, video-calls')"

  note "## webhooks 22: the subdomain is immutable (schema rule T-subdomain-immutable), stored Tenant ${H}"
  g="$(tenant_gen "${H}")"
  deny_update "webhooks 22" schema - "patch ${H} subdomain to e2e-elsewhere" tenants "${H}" '.spec.subdomain="e2e-elsewhere"' "k patch tenant ${H} --type=merge -p '{\"spec\":{\"subdomain\":\"e2e-elsewhere\"}}'" "${M_IMMUTABLE}"
  expect_allowed "webhooks 22" "patch ${H} subdomain to its own value" "k patch tenant ${H} --type=merge -p '{\"spec\":{\"subdomain\":\"${H}\"}}'"
  try "k get tenant ${H} -o jsonpath='{.spec.subdomain} {.metadata.generation}'"
  [[ "${OUT}" == "${H} ${g}" ]]
  check "webhooks 22" "${H} keeps subdomain ${H} and generation ${g}" $? "${OUT}"

  note "## webhooks 23: subdomain uniqueness on create (rule T-subdomain-unique)"
  doc acme-two.json "$(tenant_new acme-two acme '.spec.features=$min')"
  deny_create "webhooks 23" tenant T-subdomain-unique "dry-run create of acme-two with subdomain acme" tenants "acme-two.json" "$(m_taken acme acme)"
  USER_VIEW="k create -f \$M/acme-two.json" deny_create "webhooks 23" tenant T-subdomain-unique "real create of acme-two with subdomain acme" tenants acme-two.json "$(m_taken acme acme)"
  try "k get tenant acme-two"
  [[ "${RC}" -ne 0 && "${OUT}" == *NotFound* ]]
  check "webhooks 23" "no Tenant acme-two exists" $?

  note "## webhooks 24: uniqueness does not block updates (${H})"
  expect_allowed "webhooks 24" "re-apply ${H} unchanged" "k apply --server-side --field-manager=tlm-e2e -f \$M/${H}.json"
  expect_allowed "webhooks 24" "change ${H} displayName" "k patch tenant ${H} --type=merge -p '{\"spec\":{\"displayName\":\"e2e hooks renamed\"}}'"
  note "  The conflicting pair's unrelated updates are in 65-subdomain-conflict.txt."

  note "## webhooks 25: creates, merge patches and server-side applies all run the rules (criteria 13, 14, 18, 20)"
  denied_three_ways "webhooks 25" T-feature-unknown "webhooks 13 features.chat-bots" '{"spec":{"features":{"chat-bots":{"enabled":true}}}}' "$(m_unknown chat-bots)"
  denied_three_ways "webhooks 25" T-feature-plan "webhooks 14 free with e2e-subscription-only enabled" '{"spec":{"features":{"e2e-subscription-only":{"enabled":true}}}}' \
    "$(m_plan e2e-subscription-only free subscription .enabled)"
  denied_three_ways "webhooks 25" T-dependency "webhooks 18 auth disabled" '{"spec":{"features":{"auth":{"enabled":false}}}}' \
    "$(m_dep_disabled auth 'messaging, notification, realtime-gateway, workspace')"
  denied_three_ways "webhooks 25" T-param-min "webhooks 20 video-calls maxParticipants 1" "$(printf "${vp}" 1)" \
    "$(m_param video-calls maxParticipants 'Invalid value: 1: must be greater than or equal to 2')"

  note "## webhooks 26: a server dry-run stores nothing"
  try "k get tenant e2e-probe"
  [[ "${RC}" -ne 0 && "${OUT}" == *NotFound* ]]
  check "webhooks 26" "after every dry-run above, Tenant e2e-probe does not exist" $?
  local rv0 rv1
  rv0="$(k get tenant "${T2}" -o jsonpath='{.metadata.resourceVersion} {.spec.displayName}')"
  expect_allowed "webhooks 26" "dry-run merge patch of ${T2} displayName" "k patch tenant ${T2} --type=merge --dry-run=server -p '{\"spec\":{\"displayName\":\"e2e dry-run\"}}'"
  rv1="$(k get tenant "${T2}" -o jsonpath='{.metadata.resourceVersion} {.spec.displayName}')"
  note "  ${T2} resourceVersion and displayName before: ${rv0}; after: ${rv1}"
  [[ "${rv0}" == "${rv1}" ]]
  check "webhooks 26" "the accepted dry-run changed nothing on ${T2}" $?
}

wh_catalog() {
  ev_open 58-catalog-changes.txt "Blueprint changes under stored Tenants, ratcheting, status writes and deletes (webhooks 27, 28, 30, 31)"
  local child_rv out g
  note "## webhooks 30 case 1: delete e2e-selected while ${HL} enables it"
  print_conditions "${HL}"
  expect_allowed "webhooks 28" "delete ServiceBlueprint e2e-selected while ${HL} uses it" "k delete serviceblueprint e2e-selected"
  wait_until 120 "E2eSelectedServiceReady gone from ${HL}" bash -c "kubectl --context ${CONTEXT} get tenant ${HL} -o json |
    jq -e '[.status.conditions[]?|select(.type==\"E2eSelectedServiceReady\")]|length==0' >/dev/null"
  check "webhooks 30" "${HL}: the unknown key is ignored; E2eSelectedServiceReady is gone" $?
  print_conditions "${HL}"
  note "  operator log lines about e2e-selected for ${HL} (an unknown key is ignored and logged):"
  operator_logs --since=5m 2>/dev/null | grep -F "${HL}" | grep -F 'e2e-selected' | tail -3 | redact_pii | tee -a "${EV}"
  expect_allowed "webhooks 30" "unrelated update of ${HL} (displayName) while its stored spec names a deleted blueprint (ratcheting)" \
    "k patch tenant ${HL} --type=merge -p '{\"spec\":{\"displayName\":\"e2e hooks sel renamed\"}}'"
  wait_until 120 "${HL} status for the new generation" tenant_settled "${HL}"
  check "webhooks 27" "${HL}: status.observedGeneration reaches the new generation (status writes land on a Tenant that would fail validation)" $?
  expect_allowed "webhooks 30" "remove features.e2e-selected from ${HL} (the fix)" "k patch tenant ${HL} --type=json -p '[{\"op\":\"remove\",\"path\":\"/spec/features/e2e-selected\"}]'"

  note "## webhooks 30 case 2: lower a bound below a stored parameter, with a served test kind (hack/e2e/e2e-gadget-crd.yaml)"
  cmd "k apply --server-side --field-manager=tlm-e2e -f hack/e2e/e2e-gadget-crd.yaml"
  cmd "k wait --for=condition=Established crd/e2egadgets.e2e.example.test --timeout=60s"
  cmd "k apply --server-side --field-manager=tlm-e2e -f hack/e2e/blueprint-param-bound.yaml -f hack/e2e/blueprint-plan-drop.yaml"
  MINIMAL_FEATURES="$(minimal_features)"
  create_tenant "webhooks 30" "${R}" "${R}" '.spec.features=($min + {"e2e-bounded":{"enabled":true,"parameters":{"limit":80}},"e2e-plan-drop":{"enabled":true}})'
  wait_until 300 "E2eGadget tenant-${R}/e2e-bounded with limit 80" bash -c \
    "[[ \"\$(kubectl --context ${CONTEXT} -n tenant-${R} get e2egadgets.e2e.example.test e2e-bounded -o jsonpath='{.spec.limit}' 2>/dev/null)\" == 80 ]]"
  check "webhooks 30" "the operator created E2eGadget e2e-bounded with spec.limit 80" $?
  child_rv="$(k -n "tenant-${R}" get e2egadgets.e2e.example.test e2e-bounded -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null)"
  expect_allowed "webhooks 31" "lower e2e-bounded's maximum to 50 while ${R} uses limit 80" \
    "k patch serviceblueprint e2e-bounded --type=merge -p '{\"spec\":{\"parameters\":{\"limit\":{\"maximum\":50}}}}'"
  wait_until 120 "E2eBoundedServiceReady=False/ParameterInvalid on ${R}" bash -c "kubectl --context ${CONTEXT} get tenant ${R} -o json |
    jq -e '[.status.conditions[]?|select(.type==\"E2eBoundedServiceReady\" and .status==\"False\" and .reason==\"ParameterInvalid\")]|length==1' >/dev/null"
  check "webhooks 30" "${R}: E2eBoundedServiceReady=False, reason ParameterInvalid" $?
  print_conditions "${R}"
  try "k -n tenant-${R} get e2egadgets.e2e.example.test e2e-bounded -o jsonpath='{.spec.limit} {.metadata.resourceVersion}'"
  [[ "${OUT}" == "80 ${child_rv}" ]]
  check "webhooks 30" "the child is not updated: spec.limit 80, resourceVersion ${child_rv}" $? "${OUT}"
  expect_allowed "webhooks 30" "unrelated update of ${R} (displayName) while its limit breaks the new maximum" \
    "k patch tenant ${R} --type=merge -p '{\"spec\":{\"displayName\":\"e2e ratchet renamed\"}}'"
  wait_until 120 "${R} status for the new generation" tenant_settled "${R}"
  check "webhooks 27" "${R}: status.observedGeneration reaches the new generation" $?
  deny_update "webhooks 30" tenant T-param-max "change ${R}'s limit to 90 (a new violation)" tenants "${R}" '.spec.features["e2e-bounded"].parameters.limit=90' \
    "k patch tenant ${R} --type=merge -p '{\"spec\":{\"features\":{\"e2e-bounded\":{\"parameters\":{\"limit\":90}}}}}'" \
    "$(m_param e2e-bounded limit 'Invalid value: 90: must be less than or equal to 50')"
  expect_allowed "webhooks 30" "fix ${R}'s limit to 40" "k patch tenant ${R} --type=merge -p '{\"spec\":{\"features\":{\"e2e-bounded\":{\"parameters\":{\"limit\":40}}}}}'"
  wait_until 120 "E2eGadget limit 40" bash -c \
    "[[ \"\$(kubectl --context ${CONTEXT} -n tenant-${R} get e2egadgets.e2e.example.test e2e-bounded -o jsonpath='{.spec.limit}')\" == 40 ]]"
  check "webhooks 30" "after the fix the child gets spec.limit 40" $?

  note "## webhooks 30 case 3: remove free from e2e-plan-drop's plans while free ${R} enables it"
  expect_allowed "webhooks 31" "set e2e-plan-drop plans to [subscription]" "k patch serviceblueprint e2e-plan-drop --type=merge -p '{\"spec\":{\"eligibility\":{\"plans\":[\"subscription\"]}}}'"
  wait_until 120 "E2ePlanDropServiceReady gone from ${R}" bash -c "kubectl --context ${CONTEXT} get tenant ${R} -o json |
    jq -e '[.status.conditions[]?|select(.type==\"E2ePlanDropServiceReady\")]|length==0' >/dev/null"
  check "webhooks 30" "${R}: the blueprint no longer applies, so its condition is gone (catalog 55)" $?
  try "k get extendednamespace ${R} -o jsonpath='{.spec.services}'"
  [[ "${OUT}" != *e2e-plan-drop* ]]
  check "webhooks 30" "ExtendedNamespace ${R} no longer lists e2e-plan-drop" $?
  expect_allowed "webhooks 29" "unrelated label on ${R} (metadata updates run the rules; ratcheting keeps the stored violation)" \
    "k label tenant ${R} e2e.tlm.quantaspace.com/touched=true"
  expect_allowed "webhooks 30" "dry-run of the fix: e2e-plan-drop enabled: false" \
    "k patch tenant ${R} --type=merge --dry-run=server -p '{\"spec\":{\"features\":{\"e2e-plan-drop\":{\"enabled\":false}}}}'"
  note "## webhooks 28: delete a Tenant whose stored spec now fails validation (${R} enables e2e-plan-drop on free)"
  expect_allowed "webhooks 28" "delete Tenant ${R}" "k delete tenant ${R} --wait=false"
  wait_until 300 "namespace tenant-${R} gone" bash -c "! kubectl --context ${CONTEXT} get namespace tenant-${R} >/dev/null 2>&1"
  check "webhooks 28" "${R} and its namespace are gone" $?
  cmd "k delete -f hack/e2e/blueprint-param-bound.yaml -f hack/e2e/blueprint-plan-drop.yaml --ignore-not-found"
  cmd "k delete -f hack/e2e/e2e-gadget-crd.yaml --ignore-not-found"
  note "  webhooks 31: every blueprint change above was accepted; the catalog group's delete and re-apply of notification is in 48-catalog-reactions.txt."
}

wh_blueprints() {
  ev_open 59-blueprint-validation.txt "ServiceBlueprint validation: names, dependsOn, valueMapping, parameters, paths (webhooks 32 to 37)"
  local n f vc echo_json
  note "## webhooks 32: names (CRD rule)"
  for n in "${BP_NAMES_DENIED[@]}"; do
    f="$(next_doc).json"
    doc "${f}" "$(bp_new "${n}")"
    if [[ "${n}" == Video-Calls ]]; then
      # Not a DNS-1123 subdomain either: the generic name check may answer instead of (or beside) the CEL rule.
      deny_create "webhooks 32" schema - "name ${n}" serviceblueprints "${f}" "re:(lowercase segments joined by single|a lowercase RFC 1123 subdomain)"
    else
      deny_create "webhooks 32" schema - "name ${n} (${#n} characters)" serviceblueprints "${f}" "${M_BP_NAME}"
    fi
  done
  for n in "${BP_NAMES_ACCEPTED[@]}"; do
    if k get serviceblueprint "${n}" >/dev/null 2>&1; then
      expect_allowed "webhooks 32" "name ${n} (stored; dry-run server-side apply of the shipped file)" \
        "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f ${NEXUS_DIR}/blueprints/${n}.yaml"
    else
      f="$(next_doc).json"
      doc "${f}" "$(bp_new "${n}")"
      expect_allowed "webhooks 32" "name ${n} (${#n} characters)" "k create --dry-run=server -f \$M/${f}"
    fi
  done
  note "  The video.calls, video--calls and video-2 denials with no webhook running are in 64-webhook-outage.txt."

  note "## webhooks 34: dependsOn"
  for n in Auth video.calls video-2; do
    f="$(next_doc).json"
    doc "${f}" "$(bp_merge e2e-deps "$(jq -cn --arg d "${n}" '{spec:{dependsOn:[$d]}}')")"
    deny_create "webhooks 34" schema - "dependsOn [${n}]" serviceblueprints "${f}" 'spec.dependsOn[0]' "\"${n}\""
  done
  f="$(next_doc).json"
  doc "${f}" "$(bp_new e2e-self '.spec.dependsOn=["e2e-self"]')"
  deny_create "webhooks 34" schema - "a blueprint that depends on itself" serviceblueprints "${f}" "${M_DEPENDS_SELF}"
  f="$(next_doc).json"
  doc "${f}" "$(bp_new e2e-deps '.spec.dependsOn=["e2e-not-yet"]')"
  expect_allowed "webhooks 34" "dependsOn a name that does not exist yet" "k create --dry-run=server -f \$M/${f}"
  expect_allowed "webhooks 34" "the two-blueprint cycle hack/e2e/blueprint-cycle.yaml" "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f hack/e2e/blueprint-cycle.yaml"

  note "## webhooks 35: valueMapping (rules B-vm-*)"
  local ref
  for ref in tenant.subdomain plan. features.video-calls features.video-calls.params.maxParticipants; do
    f="$(next_doc).json"
    doc "${f}" "$(bp_merge e2e-vm "$(jq -cn --arg v "${ref}" '{spec:{valueMapping:{x:$v}}}')")"
    deny_create "webhooks 35" blueprint B-vm-ref "reference ${ref}" serviceblueprints "${f}" "re:^$(re_escape "$(m_vm x "${ref}")").+"
  done
  vc="$(yaml2json "${NEXUS_DIR}/blueprints/video-calls.yaml")"
  doc vc-misspelt.json "$(jq -c '.spec.valueMapping.maxParticipants="features.video-calls.parameters.maxParticpants"' <<<"${vc}")"
  # --force-conflicts: another manager owns the stored field; the dry-run takes no ownership.
  deny_update "webhooks 35" blueprint B-vm-own-param "video-calls mapping its own undeclared parameter maxParticpants (dry-run apply over the stored one)" \
    serviceblueprints video-calls '.spec.valueMapping.maxParticipants="features.video-calls.parameters.maxParticpants"' \
    "k apply --server-side --force-conflicts --field-manager=tlm-e2e --dry-run=server -f \$M/vc-misspelt.json" \
    "$(m_vm maxParticipants features.video-calls.parameters.maxParticpants)parameter maxParticpants is not declared in spec.parameters"
  f="$(next_doc).json"
  doc "${f}" "$(bp_new e2e-vm '.spec.valueMapping["auth.existingSecret"]="redis-auth"')"
  expect_allowed "webhooks 35" "a literal value (auth.existingSecret: redis-auth)" "k create --dry-run=server -f \$M/${f}"
  f="$(next_doc).json"
  doc "${f}" "$(bp_new e2e-vm '.spec.valueMapping.autoscaling="plan.autoscaling"|.spec.valueMapping["autoscaling.enabled"]="true"')"
  deny_create "webhooks 35" blueprint B-vm-collision "keys autoscaling and autoscaling.enabled together" serviceblueprints "${f}" \
    'spec.valueMapping[autoscaling.enabled]: Invalid value: "autoscaling.enabled": collides with key "autoscaling"'
  f="$(next_doc).json"
  doc "${f}" "$(bp_new e2e-vm '.spec.valueMapping["a..b"]="tenant.name"')"
  deny_create "webhooks 35" blueprint B-vm-key "key a..b (an empty segment)" serviceblueprints "${f}" \
    'spec.valueMapping[a..b]: Invalid value: "a..b": must be dot-separated names with no empty segment'
  f="$(next_doc).json"
  doc "${f}" "$(bp_new e2e-vm '.spec.valueMapping.x="plan.nosuchkey"')"
  expect_allowed "webhooks 35" "plan.nosuchkey (not in the plan table) gives a warning, not a denial" "k create --dry-run=server -f \$M/${f}" \
    'Warning:' "plan key nosuchkey is not in the tenant operator's plan table"
  f="$(next_doc).json"
  doc "${f}" "$(bp_new e2e-vm '.spec.valueMapping.x="features.e2e-nowhere.enabled"')"
  expect_allowed "webhooks 37" "features.e2e-nowhere.enabled (an unregistered blueprint) gives a warning" "k create --dry-run=server -f \$M/${f}" 'Warning:' 'e2e-nowhere'

  note "## webhooks 36: parameter schemas"
  local base='.spec.parameters.size={type:"integer",default:5,minimum:1,maximum:10}'
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-params "${base}|.spec.parameters.size.minimum=20")"
  deny_create "webhooks 36" schema - "minimum 20 above maximum 10" serviceblueprints "${f}" "${M_BOUNDS}"
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-params '.spec.parameters.label={type:"string",minimum:1}')"
  deny_create "webhooks 36" schema - "minimum on a string parameter" serviceblueprints "${f}" "${M_BOUNDS_TYPE}"
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-params '.spec.parameters.flag={type:"boolean",maximum:1}')"
  deny_create "webhooks 36" schema - "maximum on a boolean parameter" serviceblueprints "${f}" "${M_BOUNDS_TYPE}"
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-params "${base}|.spec.parameters.size.default=\"50\"")"
  deny_create "webhooks 36" blueprint B-param-default "default \"50\" on an integer" serviceblueprints "${f}" \
    'spec.parameters[size].default: Invalid value: "50": must be an integer'
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-params "${base}|.spec.parameters.size.default=0")"
  deny_create "webhooks 36" blueprint B-param-default "default 0 below minimum 1" serviceblueprints "${f}" \
    'spec.parameters[size].default: Invalid value: 0: must be greater than or equal to 1'
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-params '.spec.parameters["max.size"]={type:"integer",default:1}')"
  deny_create "webhooks 36" schema - "parameter name max.size (a dot)" serviceblueprints "${f}" "${M_PARAM_NAME}"
  expect_allowed "webhooks 36" "the video-calls schema as shipped" "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f ${NEXUS_DIR}/blueprints/video-calls.yaml"
  expect_allowed "webhooks 36" "the echo schema as shipped" "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f deploy/samples/serviceblueprint-echo.yaml"

  note "## webhooks 37: further blueprint rules, each accepted and denied"
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-params '.spec.parameters.size={type:"integer"}|.spec.valueMapping.size="features.e2e-params.parameters.size"')"
  deny_create "webhooks 37" blueprint B-param-default-needed "a mapped parameter without a default" serviceblueprints "${f}" \
    'spec.parameters[size].default: Required value: valueMapping references this parameter, so Tenants that omit it need a default'
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-params '.spec.parameters.size={type:"integer",default:1}|.spec.valueMapping.size="features.e2e-params.parameters.size"')"
  expect_allowed "webhooks 37" "the same with a default" "k create --dry-run=server -f \$M/${f}"
  local path ptype
  for path in "/a//b Exact" "/a/../b PathPrefix" "/a/./b Exact" "/a%2fb Exact" "/a/.. PathPrefix" "/a#b Exact"; do
    read -r path ptype <<<"${path}"
    f="$(next_doc).json"; doc "${f}" "$(bp_merge e2e-paths "$(jq -cn --arg p "${path}" --arg t "${ptype}" '{spec:{ingress:[{path:$p,pathType:$t,servicePort:8443}]}}')")"
    deny_create "webhooks 37" blueprint B-path "${ptype} path ${path}" serviceblueprints "${f}" \
      "re:^spec\\.ingress\\[[^]]+\\]\\.path: Invalid value: \"$(re_escape "${path}")\": .+"
  done
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-paths '.spec.ingress=[{path:"/a/b",pathType:"Exact",servicePort:8443}]')"
  expect_allowed "webhooks 37" "Exact path /a/b" "k create --dry-run=server -f \$M/${f}"
  for path in '/rooms/(' '/a(?=b)'; do
    f="$(next_doc).json"; doc "${f}" "$(bp_merge e2e-paths "$(jq -cn --arg p "${path}" '{spec:{ingress:[{path:$p,pathType:"RegularExpression",servicePort:8443}]}}')")"
    deny_create "webhooks 37" blueprint B-path-regex "RegularExpression ${path}" serviceblueprints "${f}" "re:^spec\\.ingress\\[[^]]+\\]\\.path: Invalid value: \"$(re_escape "${path}")\": not a valid RE2 expression"
  done
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-paths '.spec.ingress=[{path:"/channels/[^/]+/members",pathType:"RegularExpression",servicePort:8443}]')"
  expect_allowed "webhooks 37" "RegularExpression /channels/[^/]+/members" "k create --dry-run=server -f \$M/${f}"
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-sel '.spec.eligibility.tenantSelector={matchLabels:{"bad key":"x"}}')"
  deny_create "webhooks 37" blueprint B-selector "tenantSelector with the label key \"bad key\"" serviceblueprints "${f}" 're:^spec\.eligibility\.tenantSelector: Invalid value: '
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-cond '.spec.readiness.condition="not ok!"')"
  deny_create "webhooks 37" schema - "readiness.condition \"not ok!\" (B-readiness)" serviceblueprints "${f}" 'spec.readiness.condition'
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-api '.spec.target.apiVersion="E2E.example/V1"')"
  deny_create "webhooks 37" schema - "target.apiVersion E2E.example/V1 (B-api-version)" serviceblueprints "${f}" 'spec.target.apiVersion'
  note "## webhooks 37: what the webhook leaves to the reconciler is not enforced"
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-paths '.spec.ingress=[{path:"/login",pathType:"Exact",servicePort:8443}]')"
  expect_allowed "webhooks 37" "a second blueprint claiming auth's Exact /login (PathConflict is the reconciler's)" "k create --dry-run=server -f \$M/${f}"
}

wh_shipped() {
  ev_open 61-shipped-objects.txt "Every shipped object passes the new validation (webhooks 58)"
  local f
  for f in "${NEXUS_DIR}"/blueprints/*.yaml deploy/samples/serviceblueprint-echo.yaml hack/e2e/blueprint-*.yaml; do
    expect_allowed "webhooks 58" "${f#"${NEXUS_DIR}"/}" "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f ${f}"
  done
  for f in deploy/samples/tenant-free.yaml hack/e2e/tenant-bravo.yaml; do
    expect_allowed "webhooks 58" "${f} (stored; dry-run server-side apply)" "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f ${f}"
  done
  if k get tenant example >/dev/null 2>&1; then
    expect_allowed "webhooks 58" "deploy/samples/tenant-subscription.yaml" "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f deploy/samples/tenant-subscription.yaml"
  else
    expect_allowed "webhooks 58" "deploy/samples/tenant-subscription.yaml" "k create --dry-run=server -f deploy/samples/tenant-subscription.yaml"
  fi
  for f in hack/e2e/patch-video-on.yaml hack/e2e/patch-video-off.yaml; do
    expect_allowed "webhooks 58" "merge patch ${f} on ${T2}" "k patch tenant ${T2} --type=merge --dry-run=server --patch-file ${f}"
  done
}

wh_metrics() {
  ev_open 62-webhook-metrics.txt "Webhook metrics over HTTPS with authentication (webhooks 54)"
  local t_req after_d after_a missing before_one after_one pods t_one inc_one
  pods="$(operator_instances)"
  [[ -n "${METRICS_PODS}" && "${pods}" == "${METRICS_PODS}" ]]
  check "webhooks 54" "the operator pods are the ones the baseline came from (${METRICS_PODS}, as pod/restartCount), so no counter reset" $? "now ${pods}"
  note "## the scrape: Prometheus target for job ${WH_METRICS_JOB} (ServiceMonitor, HTTPS, bearer token)"
  printf '$ %s\n' "k get --raw /api/v1/namespaces/${OBS_NS}/services/kps-prometheus:9090/proxy/api/v1/targets?state=active | jq '<targets of job ${WH_METRICS_JOB}>'" >>"${EV}"
  OUT="$(k get --raw "/api/v1/namespaces/${OBS_NS}/services/kps-prometheus:9090/proxy/api/v1/targets?state=active" 2>&1)"
  jq -c --arg job "${WH_METRICS_JOB}" '.data.activeTargets[]|select(.labels.job==$job)|{scrapeUrl,health,lastError}' <<<"${OUT}" 2>&1 | tee -a "${EV}"
  jq -e --arg job "${WH_METRICS_JOB}" --arg ns "${OP_NS}" "${JQ_METRICS_TARGET}" <<<"${OUT}" >/dev/null 2>&1
  check "webhooks 54" "Prometheus scrapes the operator over https:// and the target is up" $?
  note "## an unauthenticated request to the metrics port is refused (API server service proxy, which forwards no credentials)"
  try "k get --raw /api/v1/namespaces/${OP_NS}/services/https:${WH_SERVICE}:metrics/proxy/metrics | head -3"
  # kubectl turns the backend's 401 into "You must be logged in to the server (... provide credentials)".
  [[ "${RC}" -ne 0 && "${OUT}" =~ (Unauthorized|Forbidden|401|403|must\ be\ logged\ in|provide\ credentials) ]] && [[ "${OUT}" != *controller_runtime* ]]
  check "webhooks 54" "the metrics endpoint refuses a request without a token" $?

  note "## one denial moves tlm_webhook_denials_total{kind=\"Tenant\",rule=\"T-feature-unknown\"}"
  wait_until 120 "a scrape after the denials so far" op_scraped_after "$(date -u +%s)"
  before_one="$(value_of Tenant/T-feature-unknown "$(prom_denials)")"
  t_one="$(date -u +%s)"
  deny_create "webhooks 54" tenant T-feature-unknown "one more unknown-key dry-run" tenants "probe-unknown.json" "$(m_unknown e2e-webhook-probe-unknown)"
  t_req="$(date -u +%s)"
  wait_until 120 "a scrape after that denial" op_scraped_after "${t_req}"
  after_d="$(prom_denials)"
  after_one="$(value_of Tenant/T-feature-unknown "${after_d}")"
  note "  Tenant/T-feature-unknown: ${before_one} -> ${after_one} (instant totals, for the record)"
  # The rise is read from the raw samples, over every operator pod, so a pod replaced in between can't hide it.
  inc_one="$(prom_increase "${t_one}" "tlm_webhook_denials_total{namespace=\"${OP_NS}\",kind=\"Tenant\",rule=\"T-feature-unknown\"}")"
  counter_rose 0 "${inc_one}" 1
  check "webhooks 54" "the denial counter rose across the denied request" $? "+${inc_one} since the request, every operator pod"

  note "## every rule we saw denied in the webhooks group moved since the baseline"
  local expected="" key
  for key in "${!DENIED[@]}"; do expected+="${key} ${DENIED[${key}]}"$'\n'; done
  expected="$(sort <<<"${expected}")"
  printf '$ %s\n' "promq 'sum by (kind, rule) (tlm_webhook_denials_total{namespace=\"${OP_NS}\"})'   # baseline, then now" >>"${EV}"
  note "  baseline:"; note "${METRICS_BEFORE_DENIALS:-  (none)}"
  note "  now:"; note "${after_d:-  (none)}"
  note "  denials we saw (kind/rule count):"; note "${expected}"
  missing="$(denials_missing "${METRICS_BEFORE_DENIALS}" "${after_d}" "${expected}")"
  [[ -n "${expected}" && -z "${missing}" ]]
  check "webhooks 54" "tlm_webhook_denials_total{kind,rule} rose for every rule we saw denied ($(grep -c . <<<"${expected}") rules)" $? "${missing//$'\n'/; }"
  after_a="$(prom_admissions)"
  printf '$ %s\n' "promq 'sum by (kind, allowed) (tlm_webhook_admission_total{namespace=\"${OP_NS}\"})'" >>"${EV}"
  note "  baseline:"; note "${METRICS_BEFORE_ADMISSIONS:-  (none)}"
  note "  now:"; note "${after_a}"
  local k_ b a
  for k_ in Tenant ServiceBlueprint; do
    b="$(value_of "${k_}/false" "${METRICS_BEFORE_ADMISSIONS}")"; a="$(value_of "${k_}/false" "${after_a}")"
    counter_rose "${b}" "${a}" "${DENIED_REQ[${k_}]:-1}"
    check "webhooks 54" "tlm_webhook_admission_total{kind=\"${k_}\",allowed=\"false\"} rose by at least the ${DENIED_REQ[${k_}]:-0} denials we saw" $? "${b} -> ${a}"
    b="$(value_of "${k_}/true" "${METRICS_BEFORE_ADMISSIONS}")"; a="$(value_of "${k_}/true" "${after_a}")"
    counter_rose "${b}" "${a}" 1
    check "webhooks 54" "tlm_webhook_admission_total{kind=\"${k_}\",allowed=\"true\"} rose" $? "${b} -> ${a}"
  done
  note "## controller-runtime's own webhook metrics, by path and code"
  try "promq 'sum by (webhook, code) (controller_runtime_webhook_requests_total{namespace=\"${OP_NS}\"})' | jq -r '.data.result[]|\"\\(.metric.webhook) \\(.metric.code) \\(.value[1])\"'"
  denial_matches "${OUT}" "re:^${WH_TENANT_PATH} 200 [1-9]" "re:^${WH_BLUEPRINT_PATH} 200 [1-9]"
  check "webhooks 54" "controller_runtime_webhook_requests_total has code 200 series for both paths (a denial is a 200)" $?
  try "promq 'sum by (webhook) (controller_runtime_webhook_latency_seconds_count{namespace=\"${OP_NS}\"})' | jq -r '.data.result[]|\"\\(.metric.webhook) \\(.value[1])\"'"
  denial_matches "${OUT}" "re:^${WH_TENANT_PATH} [1-9]" "re:^${WH_BLUEPRINT_PATH} [1-9]"
  check "webhooks 54" "controller_runtime_webhook_latency_seconds has observations for both paths" $?
  try "promq 'count(tlm_webhook_denials_total{tenant!=\"\"}) or vector(0)' | jq -r '.data.result[0].value[1]'"
  [[ "${OUT##*$'\n'}" == 0 ]]
  check "webhooks 54" "no denial series carries a tenant label" $?
}

wh_renewal() {
  ev_open 63-cert-renewal.txt "The webhook serves a renewed certificate without a restart (webhooks 46 bundle check, 47)"
  local pem="${TMP}/served.pem" ca="${TMP}/bundle.crt" s0 s1 sec0 pods0 pods1 bundle0 bundle1
  printf '$ %s\n' "k get validatingwebhookconfiguration ${WH_CONFIG} -o jsonpath='{.webhooks[0].clientConfig.caBundle}' | base64 -d > \$BUNDLE   # public CA" >>"${EV}"
  k get validatingwebhookconfiguration "${WH_CONFIG}" -o jsonpath='{.webhooks[0].clientConfig.caBundle}' | base64 -d >"${ca}" 2>/dev/null
  bundle0="$(sha256sum <"${ca}" | cut -d' ' -f1)"
  printf '$ %s\n' "k -n ${OP_NS} port-forward svc/${WH_SERVICE} <port>:443 & openssl s_client -connect 127.0.0.1:<port> -servername ${WH_SERVICE}.${OP_NS}.svc -CAfile \$BUNDLE -verify_hostname ${WH_SERVICE}.${OP_NS}.svc -verify_return_error" >>"${EV}"
  served_cert "${pem}" "${ca}"
  s0="$(serial_of "${pem}")"
  note "  served serial ${s0:-none}; ${VERIFY:-no verify result}"
  [[ "${VERIFY}" == *"Verify return code: 0 (ok)"* ]]
  check "webhooks 46" "the caBundle verifies the served certificate for ${WH_SERVICE}.${OP_NS}.svc" $?
  sec0="$(secret_cert_serial)"
  note "  ${WH_TLS_SECRET} tls.crt serial ${sec0} (public certificate; tls.key is never read)"
  pods0="$(operator_instances)"
  cmd "k -n ${OP_NS} delete secret ${WH_TLS_SECRET}"
  wait_until 300 "cert-manager to issue a new serving certificate" bash -c \
    "s=\$(kubectl --context ${CONTEXT} -n ${OP_NS} get secret ${WH_TLS_SECRET} -o 'jsonpath={.data.tls\\.crt}' 2>/dev/null | base64 -d | openssl x509 -noout -serial 2>/dev/null); [[ -n \"\$s\" && \"\$s\" != serial=${sec0} ]]"
  check "webhooks 47" "the Secret holds a new certificate" $? "now $(secret_cert_serial)"
  served_new() {   # by every replica: each one reloads its own copy of the Secret
    local p
    for p in ${pods0}; do served_cert "${pem}" "" "${p%/*}" && [[ "$(serial_of "${pem}")" != "${s0}" ]] || return 1; done
    [[ -n "${pods0}" ]]
  }
  wait_until 300 "every operator pod to serve the new certificate" served_new
  check "webhooks 47" "within 5 minutes every operator pod's webhook serves a new serial" $?
  s1="$(serial_of "${pem}")"
  note "  served serial ${s0} -> ${s1}"
  pods1="$(operator_instances)"
  [[ -n "${pods0}" && "${pods1}" == "${pods0}" ]]
  check "webhooks 47" "the same pods with the same restartCounts: ${pods0} -> ${pods1}" $?
  k get validatingwebhookconfiguration "${WH_CONFIG}" -o jsonpath='{.webhooks[0].clientConfig.caBundle}' | base64 -d >"${ca}" 2>/dev/null
  bundle1="$(sha256sum <"${ca}" | cut -d' ' -f1)"
  note "  sha256(caBundle) ${bundle0} -> ${bundle1}"
  [[ "${bundle0}" == "${bundle1}" ]]
  check "webhooks 47" "the caBundle did not change (the CA in between)" $?
  denied_create "webhooks 47" T-feature-unknown "a webhooks 13 denial after the renewal" '{"spec":{"features":{"chat-bots":{"enabled":true}}}}' "$(m_unknown chat-bots)"
}

wh_outage() {
  ev_open 64-webhook-outage.txt "Webhook outage: operator scaled to 0, then the configuration removed (webhooks 22, 28, 32, 52)"
  local t0 inv1 inv2 d f
  load_blueprints
  inv1="$(inventory "${T1}"; inventory "${T2}")"
  doc outage.json "$(tenant_new e2e-outage e2e-outage '.spec.features=$min')"
  create_tenant "webhooks 28" e2e-outage-del e2e-outage-del '.spec.features=$min'
  note "## setup for the deletion cases: e2e-outage-held carries a dummy finalizer and is deleted before the outage; e2e-outage-fg is deleted in the foreground during it"
  HELD_TENANTS=1
  create_tenant "webhooks 28" e2e-outage-held e2e-outage-held '.metadata.finalizers=["'"${HOLD_FINALIZER}"'"]|.spec.features=$min'
  create_tenant "webhooks 28" e2e-outage-fg e2e-outage-fg '.spec.features=$min'
  wait_until 300 "e2e-outage-fg settled" tenant_settled e2e-outage-fg
  cmd "k delete tenant e2e-outage-held --wait=false"
  try "k get tenant e2e-outage-held -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}'"
  [[ "${OUT}" == 20*"${HOLD_FINALIZER}"* ]]
  check "webhooks 28" "e2e-outage-held is being deleted and waits on ${HOLD_FINALIZER}" $?
  wait_until 300 "e2e-outage-held cleaned up, holding only ${HOLD_FINALIZER}" tenant_is e2e-outage-held ".metadata.finalizers==[\"${HOLD_FINALIZER}\"]"
  check "webhooks 23" "the operator finished e2e-outage-held's cleanup before the outage: only ${HOLD_FINALIZER} is left" $?
  OPERATOR_REPLICAS="$(k -n "${OP_NS}" get deploy "${OP_DEPLOY}" -o jsonpath='{.spec.replicas}')"
  save_operator_log
  OPERATOR_SCALED_DOWN=1
  note "## $(date -u +%T) scale the tenant operator to 0"
  scale_operator 0
  wait_until 120 "the tenant operator pods to go" bash -c "[[ -z \"\$(kubectl --context ${CONTEXT} -n ${OP_NS} get pods -l ${OP_SELECTOR} -o name)\" ]]"
  note "## $(date -u +%T) webhooks 52: a Tenant apply fails, naming the webhook"
  t0=${SECONDS}
  try "k apply --server-side --field-manager=tlm-e2e -f \$M/outage.json"
  d=$((SECONDS - t0))
  [[ "${RC}" -ne 0 ]] && webhook_down "${OUT}" "${WH_TENANT}"
  check "webhooks 52" "the apply fails with 'failed calling webhook \"${WH_TENANT}\"' in ${d}s (timeoutSeconds 5)" $?
  [[ "${d}" -le 10 ]]
  check "webhooks 52" "it failed within 10s" $? "${d}s"
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-outage)"
  try "k create -f \$M/${f}"
  [[ "${RC}" -ne 0 ]] && webhook_down "${OUT}" "${WH_BLUEPRINT}"
  check "webhooks 52" "a ServiceBlueprint create fails with 'failed calling webhook \"${WH_BLUEPRINT}\"'" $?
  note "## $(date -u +%T) webhooks 28, 52: a delete still succeeds"
  expect_allowed "webhooks 28" "delete Tenant e2e-outage-del while the webhook is down" "k delete tenant e2e-outage-del --wait=false"
  note "## $(date -u +%T) webhooks 28, 52: an object being deleted skips the webhook (matchConditions), so finalization works while it is down"
  try "k get validatingwebhookconfiguration ${WH_CONFIG} -o jsonpath='{range .webhooks[*]}{.name}: {.matchConditions}{\"\\n\"}{end}'"
  expect_allowed "webhooks 28" "remove ${HOLD_FINALIZER} from e2e-outage-held (an UPDATE of an object with a deletionTimestamp)" \
    "k patch tenant e2e-outage-held --type=json -p '$(finalizer_remove_patch "$(tenant_json e2e-outage-held)" "${HOLD_FINALIZER}")'"
  wait_until 60 "e2e-outage-held gone" tenant_absent e2e-outage-held
  check "webhooks 28" "e2e-outage-held is finalized and gone while the operator is at 0" $?
  [[ "$(k get tenants -l "${E2E_LABEL}=true" -o json | jq --arg f "${HOLD_FINALIZER}" '[.items[]|select((.metadata.finalizers // [])|index($f))]|length')" == 0 ]] && HELD_TENANTS=0
  expect_allowed "webhooks 28" "foreground delete of e2e-outage-fg (the garbage collector removes foregroundDeletion by an UPDATE)" \
    "k delete tenant e2e-outage-fg --cascade=foreground --wait=false"
  sleep 20
  cmd "k get tenant e2e-outage-fg -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}{\"\\n\"}'"
  tenant_is e2e-outage-fg '.metadata.deletionTimestamp != null and ((.metadata.finalizers // [])|index("tlm.quantaspace.com/cleanup")) != null'
  check "webhooks 23" "the foreground delete of e2e-outage-fg is accepted during the outage, and the Tenant waits on tlm.quantaspace.com/cleanup while the operator is at 0" $? \
    "$(k get tenant e2e-outage-fg -o jsonpath='{.metadata.finalizers}' 2>/dev/null)"

  note "## $(date -u +%T) webhooks 22, 52: schema rules still deny"
  deny_update "webhooks 22" schema - "patch ${H} subdomain while the webhook is down" tenants "${H}" '.spec.subdomain="e2e-elsewhere"' "k patch tenant ${H} --type=merge -p '{\"spec\":{\"subdomain\":\"e2e-elsewhere\"}}'" "${M_IMMUTABLE}"
  note "## $(date -u +%T) webhooks 32: remove the configuration too; the name rule still holds"
  if remove_webhook; then
    local n
    for n in video.calls video--calls video-2; do
      f="$(next_doc).json"; doc "${f}" "$(bp_new "${n}")"
      deny_create "webhooks 32" schema - "name ${n} with the operator at 0 and no TLM webhook configuration" serviceblueprints "${f}" "${M_BP_NAME}"
    done
    try "k get validatingwebhookconfigurations -o name | grep -c tlm || true"
    note "## $(date -u +%T) restore the configuration"
    cmd "k create -f \"\${WEBHOOK_BACKUP}\"" && WEBHOOK_REMOVED=0
    check "webhooks 52" "the webhook configuration is back" "${WEBHOOK_REMOVED}"
  else
    check "webhooks 32" "the webhook configuration could be saved and removed" 1
  fi
  note "## $(date -u +%T) existing Tenants keep their objects"
  inv2="$(inventory "${T1}"; inventory "${T2}")"
  [[ -n "${inv1}" && "${inv1}" == "${inv2}" ]]
  check "webhooks 52" "${T1} and ${T2} keep every object and spec during the outage ($(grep -c . <<<"${inv2}") objects)" $?
  note "## $(date -u +%T) scale back up; the same apply succeeds with no other action"
  scale_operator "${OPERATOR_REPLICAS}"
  wait_until 180 "the tenant operator Available" operator_available
  OPERATOR_SCALED_DOWN=0
  wait_until 60 "the webhook to answer" webhook_answers
  expect_allowed "webhooks 52" "the same apply of e2e-outage" "k apply --server-side --field-manager=tlm-e2e -f \$M/outage.json"
  wait_until 300 "e2e-outage-del gone" tenant_absent e2e-outage-del
  check "webhooks 28" "Tenant e2e-outage-del, deleted during the outage, is cleaned up and gone once the operator is back" $?
  wait_until 300 "e2e-outage-fg gone" tenant_absent e2e-outage-fg
  check "webhooks 23" "the foreground delete of e2e-outage-fg completes once the operator is back" $?
  try "k get tenant e2e-outage-fg; k get extendednamespace e2e-outage-fg"
  [[ "$(grep -c NotFound <<<"${OUT}")" -eq 2 ]]
  check "webhooks 52" "e2e-outage-fg is fully gone: the Tenant and its ExtendedNamespace" $?
}

wh_teardown() {
  note "## teardown: e2e Tenants, test blueprints, echo if we created it"
  delete_e2e_tenants
  cmd "k delete serviceblueprints -l ${E2E_LABEL}=true --ignore-not-found"
  [[ "${ECHO_CREATED}" -eq 1 ]] && cmd "k delete serviceblueprint echo --ignore-not-found"
  cmd "k delete -f hack/e2e/e2e-gadget-crd.yaml --ignore-not-found"
  ensure_ready "${T1}" "${T2}"
  check "webhooks 56" "${T1} and ${T2} are Ready after the webhooks group" $?
}

# ---------------------------------------------------------------------------------------------------
# Group conflict: the older Tenant keeps a contested subdomain

group_conflict() {
  WEBHOOK_GROUPS_RAN=1
  mkdir -p "${M}"
  cf_pair || return 0
  cf_ordering
  return 0
}

cf_pair() {
  ev_open 65-subdomain-conflict.txt "Two Tenants with one subdomain: the older keeps the host (webhooks 9 VideoService, 24, 38, 39, 41, 42, 44)"
  ensure_ready "${T1}" "${T2}" || { check "setup" "both Tenants Ready" 1; return 1; }
  [[ -n "${MINIMAL_FEATURES}" && "${MINIMAL_FEATURES}" != '{}' ]] || MINIMAL_FEATURES="$(minimal_features)"
  [[ -s "${M}/probe-unknown.json" ]] || doc probe-unknown.json "$(tenant_new e2e-webhook-probe e2e-webhook-probe '.spec.features={"e2e-webhook-probe-unknown":{"enabled":true}}')"
  extract_ca || { check "setup" "root CA extracted" 1; return 1; }
  delete_e2e_tenants
  local host="${CONFLICT_SUB}.${ROOT_DOMAIN}" base="${EVIDENCE_DIR}/65-httproute" ca cb a1 a2 b1 b2 t_req snap1 snap2 g lbl restarted
  note "## setup: route watch, webhook removed, ${CA_T} then ${CB_T} with subdomain ${CONFLICT_SUB}, webhook restored"
  printf '$ %s\n' "kubectl get httproutes -A -w --output-watch-events -o wide > 65-httproute.watch & (every 1s) k get httproutes -A -o json | jq '<epoch ns name hostnames>' > 65-httproute.samples" >>"${EV}"
  start_route_watch "${base}"
  remove_webhook || { stop_route_watch; check "setup" "webhook configuration removed" 1; return 1; }
  create_tenant "conflict 38" "${CA_T}" "${CONFLICT_SUB}" '.spec.features={"video-calls":{"enabled":true}}'
  note "  waiting 3s so that the two creationTimestamps differ by at least 2s"
  sleep 3
  create_tenant "conflict 38" "${CB_T}" "${CONFLICT_SUB}"
  restore_webhook
  check "setup" "the webhook configuration is restored and answers" $?
  ca="$(k get tenant "${CA_T}" -o jsonpath='{.metadata.creationTimestamp}')"; cb="$(k get tenant "${CB_T}" -o jsonpath='{.metadata.creationTimestamp}')"
  note "  creationTimestamp ${CA_T}=${ca} ${CB_T}=${cb}"
  (($(epoch "${cb}") - $(epoch "${ca}") >= 2))
  check "conflict 38" "${CB_T} was created at least 2s after ${CA_T}" $?

  wait_until "${READY_TIMEOUT}" "Tenant ${CA_T} Ready" tenant_ready "${CA_T}"
  check "conflict 38" "${CA_T} reaches TenantReady=True" $?
  wait_until "${READY_TIMEOUT}" "${CB_T} settled in SubdomainConflict" is_loser "${CB_T}" "${CONFLICT_SUB}" "${CA_T}"
  check "conflict 38" "${CB_T}: IngressReady=False/SubdomainConflict naming ${CONFLICT_SUB} and ${CA_T}; TenantReady=False; phase Degraded; empty URL" $?
  sleep 3   # a few samples of the settled state
  stop_route_watch
  print_conditions "${CA_T}"; print_conditions "${CB_T}"
  is_holder "${CA_T}" "${CONFLICT_SUB}"
  check "conflict 38" "${CA_T}: no SubdomainConflict and status.url https://${host}" $?
  [[ "$(cond "${CA_T}" IngressReady status)" == True ]]
  check "conflict 38" "${CA_T}: IngressReady=True" $?
  try "k -n tenant-${CA_T} get httproutes.gateway.networking.k8s.io -o jsonpath='{range .items[*]}{.metadata.name} {.spec.hostnames}{\"\\n\"}{end}'"
  [[ -n "${OUT}" ]] && ! grep -v "\[\"${host}\"\]" <<<"${OUT}" | grep -q .
  check "conflict 38" "every HTTPRoute in tenant-${CA_T} carries only ${host}" $?
  note "## conflict 39: ${CB_T} still provisions its namespace and child CRs, and has no HTTPRoute or BackendTLSPolicy"
  load_blueprints
  try "k get extendednamespace ${CB_T} -o jsonpath='{.spec.services}'; echo; k -n tenant-${CB_T} get httproutes,backendtlspolicies -o name"
  [[ "$(k -n "tenant-${CB_T}" get httproutes.gateway.networking.k8s.io,backendtlspolicies.gateway.networking.k8s.io -o name 2>/dev/null | grep -c .)" -eq 0 ]]
  check "conflict 39" "tenant-${CB_T} has no HTTPRoute and no BackendTLSPolicy" $?
  local bp missing=""
  # Children come in dependency order, so the last (realtime-gateway) can lag the conflict condition.
  all_children() { local b; for b in "${FREE_SERVICES[@]}"; do child_json "${CB_T}" "${b}" >/dev/null || return 1; done; }
  wait_until "${READY_TIMEOUT}" "every applicable child CR of ${CB_T}" all_children
  for bp in "${FREE_SERVICES[@]}"; do child_json "${CB_T}" "${bp}" >/dev/null || missing+="${bp} "; done
  [[ -z "${missing}" ]] && [[ "$(cond "${CB_T}" NamespaceReady status)" == True ]]
  check "conflict 38" "${CB_T}: NamespaceReady=True and every applicable child CR exists" $? "missing: ${missing}"

  note "## webhooks 9: ${CA_T} enables video-calls with no parameters"
  try "k get tenant ${CA_T} -o jsonpath='{.spec.features.video-calls}'"
  [[ "${OUT}" == '{"enabled":true}' ]]
  check "webhooks 9" "stored Tenant ${CA_T} has no video-calls parameters" $? "${OUT}"
  try "k -n tenant-${CA_T} get ${BP_RESOURCE[video-calls]:-videoservices.nexus.quantaspace.com} video-calls -o jsonpath='{.spec.maxParticipants}'"
  [[ "${OUT}" == 50 ]]
  check "webhooks 9" "its VideoService gets maxParticipants 50 from the operator" $?

  note "## conflict 39: the route log over the setup, and traffic"
  printf '$ %s\n' "route_samples_ok 65-httproute.samples ${host} tenant-${CA_T} ${CONFLICT_MAX_ROUTE_SECONDS}" >>"${EV}"
  note "  samples with ${host}: $(awk -v h="${host}" '$2 != "--" && $4 ~ h {print $2}' "${base}.samples" | sort | uniq -c | tr -s ' \n' ' ')"
  route_samples_ok "${base}.samples" "${host}" "tenant-${CA_T}" "${CONFLICT_MAX_ROUTE_SECONDS}"
  check "conflict 39" "only tenant-${CA_T} carried ${host}, or any other route with it was gone within ${CONFLICT_MAX_ROUTE_SECONDS}s" $?
  grep -F "${host}" "${base}.watch" | head -30 | tee -a "${EV}" >/dev/null
  wait_until 60 "the first $(route_want POST /login auth) on ${host}/login" gw_correct "${CONFLICT_SUB}" POST /login auth
  t_req="$(date -u +%s)"
  a1="$(login_count "${CA_T}" "${t_req}")"; b1="$(login_count "${CB_T}" "${t_req}")"
  for _ in 1 2 3; do gw "${CONFLICT_SUB}" POST /login; done
  [[ "${GW_CODE}/${GW_SVC}" == "$(route_want POST /login auth)" ]]
  check "conflict 39" "POST https://${host}/login gives $(route_code POST /login auth) from auth (X-Nexus-Service)" $? "got ${GW_CODE}/${GW_SVC:--}"
  t_req="$(date -u +%s)"
  a2="$(login_count "${CA_T}" "${t_req}")"; b2="$(login_count "${CB_T}" "${t_req}")"
  note "  /login $(route_code POST /login auth) counters: ${CA_T} ${a1} -> ${a2}, ${CB_T} ${b1} -> ${b2}"
  counter_rose "${a1}" "${a2}" 3 && counter_same "${b1}" "${b2}"
  check "conflict 39" "the requests were counted by tenant-${CA_T}'s auth only" $?

  note "## webhooks 24: both Tenants of the pair accept an unrelated update"
  expect_allowed "webhooks 24" "label ${CA_T}" "k label tenant ${CA_T} e2e.tlm.quantaspace.com/touched=true"
  expect_allowed "webhooks 24" "label ${CB_T}" "k label tenant ${CB_T} e2e.tlm.quantaspace.com/touched=true"
  expect_allowed "webhooks 24" "change ${CB_T} displayName" "k patch tenant ${CB_T} --type=merge -p '{\"spec\":{\"displayName\":\"Beta renamed\"}}'"

  note "## conflict 44: a third claimant is denied; the loser cannot move its subdomain"
  doc gamma.json "$(tenant_new gamma "${CONFLICT_SUB}" '.spec.features=$min')"
  USER_VIEW="k create -f \$M/gamma.json" deny_create "conflict 44" tenant T-subdomain-unique "create gamma with subdomain ${CONFLICT_SUB}" tenants gamma.json \
    "re:^spec\\.subdomain: Invalid value: \"${CONFLICT_SUB}\": already used by Tenant (${CA_T}|${CB_T})"
  try "k get tenant gamma"
  [[ "${OUT}" == *NotFound* ]]
  check "conflict 44" "gamma does not exist" $?
  g="$(tenant_gen "${CB_T}")"
  deny_update "conflict 44" schema - "patch ${CB_T} subdomain to ${CB_T}-free" tenants "${CB_T}" ".spec.subdomain=\"${CB_T}-free\"" "k patch tenant ${CB_T} --type=merge -p '{\"spec\":{\"subdomain\":\"${CB_T}-free\"}}'" "${M_IMMUTABLE}"
  [[ "$(k get tenant "${CB_T}" -o jsonpath='{.spec.subdomain} {.metadata.generation}')" == "${CONFLICT_SUB} ${g}" ]]
  check "conflict 44" "${CB_T} keeps subdomain ${CONFLICT_SUB} and generation ${g}" $?

  note "## conflict 41: restart the operator while the conflict exists"
  wait_until 120 "${CB_T} settled after the updates" tenant_settled "${CB_T}"
  wait_until 120 "${CA_T} settled after the updates" tenant_settled "${CA_T}"
  conflict_snapshot() {
    local t
    for t in "${CA_T}" "${CB_T}"; do
      tenant_json "${t}" | jq -r '"\(.metadata.name) \([.status.conditions[]|select(.type=="IngressReady" or .type=="TenantReady")|"\(.type)=\(.status)/\(.reason)/\(.lastTransitionTime)"]|join(" "))"'
      routes_json "${t}" | jq -r '.items[]|"httproute \(.metadata.namespace)/\(.metadata.name) rv=\(.metadata.resourceVersion)"'
    done
  }
  snap1="$(conflict_snapshot)"
  note "${snap1}"
  restart_operator
  restarted=$?
  sleep "${RESTART_SETTLE}"
  snap2="$(conflict_snapshot)"
  note "\$ diff <(snapshot before) <(snapshot ${RESTART_SETTLE}s after the restart)"
  diff <(echo "${snap1}") <(echo "${snap2}") | tee -a "${EV}"
  [[ -n "${snap1}" && "${snap1}" == "${snap2}" && "${restarted}" -eq 0 ]]
  check "conflict 41" "another operator pod leads, and after the restart neither Tenant's IngressReady or TenantReady changed, and no HTTPRoute's resourceVersion changed" $?

  note "## conflict 42: delete the holder ${CA_T}; ${CB_T} takes the host with no edit"
  g="$(tenant_gen "${CB_T}")"
  lbl="$(k get tenant "${CB_T}" -o jsonpath='{.metadata.labels} {.metadata.annotations}')"
  local t0=${SECONDS}
  cmd "k delete tenant ${CA_T} --wait=false"
  wait_until 300 "${CB_T} Ready" tenant_ready "${CB_T}"
  check "conflict 42" "${CB_T} reaches TenantReady=True within 300s ($((SECONDS - t0))s)" $?
  is_holder "${CB_T}" "${CONFLICT_SUB}" && [[ "$(cond "${CB_T}" IngressReady status)" == True ]]
  check "conflict 42" "${CB_T}: IngressReady=True and status.url https://${host}" $?
  print_conditions "${CB_T}"
  [[ "$(tenant_gen "${CB_T}")" == "${g}" && "$(k get tenant "${CB_T}" -o jsonpath='{.metadata.labels} {.metadata.annotations}')" == "${lbl}" ]]
  check "conflict 42" "${CB_T} was not edited (generation ${g}, labels and annotations unchanged)" $?
  try "k -n tenant-${CB_T} get httproutes.gateway.networking.k8s.io -o jsonpath='{range .items[*]}{.metadata.name} {.spec.hostnames}{\"\\n\"}{end}'"
  [[ -n "${OUT}" ]] && ! grep -v "\[\"${host}\"\]" <<<"${OUT}" | grep -q .
  check "conflict 42" "tenant-${CB_T}'s HTTPRoutes carry ${host}" $?
  cmd "k wait --for=delete namespace/tenant-${CA_T} --timeout=300s"
  wait_until 90 "the first $(route_want POST /login auth) on ${host}/login from ${CB_T}" gw_correct "${CONFLICT_SUB}" POST /login auth
  b1="$(login_count "${CB_T}" "$(date -u +%s)")"
  for _ in 1 2 3; do gw "${CONFLICT_SUB}" POST /login; done
  t_req="$(date -u +%s)"
  b2="$(login_count "${CB_T}" "${t_req}")"
  note "  /login $(route_code POST /login auth) counter ${CB_T}: ${b1} -> ${b2}"
  counter_rose "${b1}" "${b2}" 3
  check "conflict 42" "curl on ${host}/login is now answered from tenant-${CB_T}" $?
  delete_e2e_tenants
  return 0
}

cf_ordering() {
  ev_open 66-conflict-ordering.txt "Same-second claimants ordered by name; three claimants; the way out (conflict 40, 42, 44)"
  local attempt ta tb host_tie="e2e-tie" host_trio="e2e-trio" t
  delete_e2e_tenants
  note "## conflict 40: two Tenants in one kubectl apply, in the same second (e2e-tie-b listed first)"
  remove_webhook || { check "setup" "webhook configuration removed" 1; return 0; }
  for attempt in 1 2 3; do
    doc tie.json "$(jq -cn --argjson b "$(tenant_new e2e-tie-b "${host_tie}" '.spec.features=$min')" \
      --argjson a "$(tenant_new e2e-tie-a "${host_tie}" '.spec.features=$min')" '{apiVersion:"v1",kind:"List",items:[$b,$a]}')"
    while ((10#$(date +%N) > 300000000)); do sleep 0.05; done   # start early in a second
    cmd "k apply --server-side --field-manager=tlm-e2e -f \$M/tie.json"
    ta="$(k get tenant e2e-tie-a -o jsonpath='{.metadata.creationTimestamp}')"; tb="$(k get tenant e2e-tie-b -o jsonpath='{.metadata.creationTimestamp}')"
    note "  attempt ${attempt}: creationTimestamp e2e-tie-a=${ta} e2e-tie-b=${tb}"
    same_second "${ta}" "${tb}" && break
    cmd "k delete tenant e2e-tie-a e2e-tie-b --wait=true"
    cmd "k wait --for=delete namespace/tenant-e2e-tie-a namespace/tenant-e2e-tie-b --timeout=300s"
  done
  restore_webhook
  same_second "${ta}" "${tb}"
  check "conflict 40" "both Tenants have the same creationTimestamp second" $?
  wait_until 300 "e2e-tie-b in SubdomainConflict" is_loser e2e-tie-b "${host_tie}" e2e-tie-a
  check "conflict 40" "e2e-tie-b (listed first, larger name) shows SubdomainConflict naming e2e-tie-a" $?
  wait_until 300 "e2e-tie-a Ready" tenant_ready e2e-tie-a
  is_holder e2e-tie-a "${host_tie}"
  check "conflict 40" "e2e-tie-a (smaller name) holds ${host_tie}.${ROOT_DOMAIN}" $?
  for t in e2e-tie-a e2e-tie-b; do print_conditions "${t}"; done
  note "  The unit test of the ordering function (older with the larger name, equal timestamps, three claimants) is in the operator's Go unit tests."

  note "## conflict 42: three claimants: e2e-trio-c, then e2e-trio-a, then e2e-trio-b (the oldest has the largest name)"
  remove_webhook || { check "setup" "webhook configuration removed" 1; return 0; }
  for t in e2e-trio-c e2e-trio-a e2e-trio-b; do
    create_tenant "conflict 42" "${t}" "${host_trio}" '.spec.features=$min'
    sleep 2.2
  done
  restore_webhook
  cmd "k get tenants -l ${E2E_LABEL}=true -o custom-columns=NAME:.metadata.name,CREATED:.metadata.creationTimestamp,SUBDOMAIN:.spec.subdomain"
  wait_until 300 "e2e-trio-c Ready" tenant_ready e2e-trio-c
  is_holder e2e-trio-c "${host_trio}"
  check "conflict 42" "the oldest, e2e-trio-c, holds the host" $?
  for t in e2e-trio-a e2e-trio-b; do
    wait_until 300 "${t} in SubdomainConflict" is_loser "${t}" "${host_trio}" e2e-trio-c
    check "conflict 42" "${t} shows SubdomainConflict naming e2e-trio-c" $?
  done
  cmd "k delete tenant e2e-trio-c --wait=false"
  wait_until 300 "e2e-trio-a Ready" tenant_ready e2e-trio-a
  is_holder e2e-trio-a "${host_trio}"
  check "conflict 42" "after the holder's delete, the older of the other two (e2e-trio-a) holds the host" $?
  wait_until 120 "e2e-trio-b naming e2e-trio-a" is_loser e2e-trio-b "${host_trio}" e2e-trio-a
  check "conflict 42" "the youngest, e2e-trio-b, stays in SubdomainConflict, now naming e2e-trio-a" $?
  for t in e2e-trio-a e2e-trio-b; do print_conditions "${t}"; done

  note "## conflict 44: the way out for e2e-trio-b: delete it, create it again with a free subdomain"
  cmd "k delete tenant e2e-trio-b --wait=true"
  cmd "k wait --for=delete namespace/tenant-e2e-trio-b --timeout=300s"
  create_tenant "conflict 44" e2e-trio-b e2e-trio-b '.spec.features=$min'
  wait_until 300 "e2e-trio-b Ready" tenant_ready e2e-trio-b
  check "conflict 44" "the recreated e2e-trio-b with subdomain e2e-trio-b reaches TenantReady=True" $?
  print_conditions e2e-trio-b
  delete_e2e_tenants
}

# ---------------------------------------------------------------------------------------------------
# webhooks 53: the webhook's log lines, after operator_log_report collected the whole operator log.

webhook_log_report() {
  ev_open 67-webhook-logs.txt "Webhook denial logs: structured, with the Tenant name, without values or personal data (webhooks 27, 53)"
  local raw="${EVIDENCE_DIR}/53-operator.log" lines n_bad seen hits f
  printf '$ %s\n' "jq -R -c 'fromjson? | select(.msg==\"denied\") | {kind, name, tenant, operation, reasons}' 53-operator.log | head -40" >>"${EV}"
  lines="$(jq -R -c 'fromjson? | select(.msg=="denied")' "${raw}" 2>/dev/null)"
  jq -c '{kind, name, tenant, operation, reasons}' <<<"${lines}" 2>/dev/null | head -40 | redact_pii | tee -a "${EV}" >/dev/null
  note "  denial lines: $(grep -c . <<<"${lines}"); by kind and reasons:"
  jq -r '"\(.kind) \(.reasons|join(","))"' <<<"${lines}" 2>/dev/null | sort | uniq -c | tee -a "${EV}" >/dev/null
  seen=0
  for f in "${!DENIED_REQ[@]}"; do seen=$((seen + DENIED_REQ[${f}])); done
  [[ "$(grep -c . <<<"${lines}")" -ge "${seen}" && "${seen}" -gt 0 ]]
  check "webhooks 53" "at least one denial line per webhook denial we saw (${seen})" $?
  n_bad="$(jq -c "select((${JQ_DENIAL_LINE})|not)" <<<"${lines}" 2>/dev/null | grep -c .)"
  [[ -n "${lines}" && "${n_bad}" -eq 0 ]]
  check "webhooks 53" "every denial line has kind, name, operation and rule IDs, and tenant=<name> for Tenants" $? "${n_bad} lines without"
  printf '$ %s\n' "grep -ciE 'password|token|BEGIN .*PRIVATE|@example\\.com|Lovelace|Doe' 53-operator.log" >>"${EV}"
  hits="$(grep -ciE 'password|token|BEGIN .*PRIVATE|@example\.com|Lovelace|Doe' "${raw}")"
  note "  ${hits}"
  [[ "${hits}" -eq 0 ]]
  check "webhooks 53" "the webhooks 53 grep over the full operator log returns nothing" $?
  printf '$ %s\n' "pii_scan 53-operator.log   # any email address or fixture admin name; file:line only" >>"${EV}"
  hits="$(pii_scan "${raw}" | tr '\n' ' ')"
  note "  ${hits:-none}"
  [[ -z "${hits}" ]]
  check "webhooks 53" "no email address and no admin name (${PII_NAMES}) in the operator log" $?
  printf '$ %s\n' "secret_scan 53-operator.log" >>"${EV}"
  hits="$(secret_scan "${raw}" | tr '\n' ' ')"
  [[ -z "${hits}" ]]
  check "webhooks 53" "the secret pattern scan finds nothing in the operator log" $? "${hits}"
  printf '$ %s\n' "grep -c 'denied the request' 53-operator.log" >>"${EV}"
  hits="$(grep -c 'denied the request' "${raw}")"
  note "  ${hits}"
  [[ "${hits}" -eq 0 ]]
  check "webhooks 27" "the operator never logged an admission refusal of its own writes" $?
  note "  The personal-data scan of every evidence file is in 69-e2e-summary.txt."
}

# ---------------------------------------------------------------------------------------------------
# Cleanup (called from tenant-e2e.sh's EXIT trap) and self-tests

# wh_cleanup runs from the EXIT trap on every exit path (tenant-e2e.sh also turns INT, TERM and HUP into an
# exit). It stops the route watch, the sampler (and the kubectl it may be running) and any port-forward, puts
# back the webhook configuration if we removed it, and releases any Tenant still holding our dummy finalizer.
# The -v=9 captures need nothing here: each is deleted right after it is read, and TMP (mode 0700) goes with
# the rest of cleanup.
wh_cleanup() {
  rm -f "${TMP}/routewatch.on"
  local p
  for p in "${SAMPLER_PID}" "${WATCH_PID}" "${PF_PID}"; do
    [[ -n "${p}" ]] || continue
    pkill -P "${p}" 2>/dev/null
    kill "${p}" 2>/dev/null
    wait "${p}" 2>/dev/null
  done
  SAMPLER_PID="" WATCH_PID="" PF_PID=""
  if [[ "${WEBHOOK_REMOVED}" -eq 1 && -s "${WEBHOOK_BACKUP}" ]]; then
    echo "==> restoring validatingwebhookconfiguration ${WH_CONFIG}" >&2
    k create -f "${WEBHOOK_BACKUP}" >&2 || echo "==> restore failed; reapply it with hack/deploy-operator.sh tenant" >&2
    WEBHOOK_REMOVED=0
  fi
  [[ "${HELD_TENANTS}" -eq 1 ]] && release_held_tenants
  HELD_TENANTS=0
}

# wh_self_test: run inside tenant-e2e.sh's self_test, so it uses its t helper and counters. Never name a local
# n or fails here: t counts with those.
wh_self_test() {
  local fx="${ROOT}/hack/e2e/selftest" vwc ok_shape out f
  local sw sc so ok_obj multi one down_wh
  sw="$(jq -c . "${fx}/status-webhook-denial.json")"; sc="$(jq -c . "${fx}/status-schema-denial.json")"; so="$(jq -c . "${fx}/status-outage.json")"
  ok_obj='{"apiVersion":"tlm.quantaspace.com/v1alpha1","kind":"Tenant","metadata":{"name":"e2e-probe"}}'
  # What kubectl prints for the same refusals: the webhook's and the schema's look alike.
  multi="$(grep -v 'I1213' "${fx}/kubectl-v8-denial.err")"
  one="The ServiceBlueprint \"video.calls\" is invalid: <nil>: Invalid value: \"object\": ${M_BP_NAME}"
  down_wh="Error from server (InternalError): Internal error occurred: $(jq -r '.details.causes[0].message' <<<"${so}")"
  local c1 c2
  c1="$(m_unknown chat-bots)"; c2="$(m_dep_disabled redis 'messaging, notification, realtime-gateway')"

  # Who denied, from the Status message.
  t "status_by_webhook on the webhook's Status" pass status_by_webhook "${sw}" "${WH_TENANT}"
  t "status_by_webhook for the other webhook" fail status_by_webhook "${sw}" "${WH_BLUEPRINT}"
  t "status_by_webhook on the schema's Status" fail status_by_webhook "${sc}" "${WH_TENANT}"
  t "status_by_webhook on an outage" fail status_by_webhook "${so}" "${WH_TENANT}"
  t "status_by_webhook on a success" fail status_by_webhook "${ok_obj}" "${WH_TENANT}"
  t "status_by_webhook when the prefix is not at the start" fail status_by_webhook "$(jq -c '.message="x: "+.message' <<<"${sw}")" "${WH_TENANT}"
  t "status_by_webhook on empty input" fail status_by_webhook "" "${WH_TENANT}"
  t "status_by_schema on the schema's Status" pass status_by_schema "${sc}"
  t "status_by_schema on the webhook's Status" fail status_by_schema "${sw}"
  t "status_by_schema on an outage" fail status_by_schema "${so}"
  t "status_by_schema on a success" fail status_by_schema "${ok_obj}"
  t "webhook_down on 'failed calling webhook'" pass webhook_down "${down_wh}" "${WH_TENANT}"
  t "webhook_down on kubectl's view of a denial" fail webhook_down "${multi}" "${WH_TENANT}"
  # The causes, exactly for webhook rules.
  t "causes exact: both causes" pass causes_match "${sw}" exact "${c1}" "${c2}"
  t "causes exact: one of two (the other is unexpected)" fail causes_match "${sw}" exact "${c1}"
  t "causes exact: a message that differs" fail causes_match "${sw}" exact "${c1}" "$(m_dep_disabled redis 'messaging, realtime-gateway, video-calls')"
  t "causes exact: the right message on another field" fail causes_match "${sw}" exact "${c1}" "${c2/\].enabled:/]:}"
  t "causes exact: a substring is not enough" fail causes_match "${sw}" exact "${c1}" "Forbidden: redis is required"
  t "causes exact: a re: pattern" pass causes_match "${sw}" exact "${c1}" 're:^spec\.features\[redis\]\.enabled: Forbidden: redis is required by .+'
  t "causes exact: a re: pattern that misses" fail causes_match "${sw}" exact "${c1}" 're:^spec\.features\[auth\]'
  t "causes loose: the CEL message inside the schema's cause" pass causes_match "${sc}" loose "${M_BP_NAME}"
  t "causes loose: another rule's message" fail causes_match "${sc}" loose "${M_DEPENDS_SELF}"
  t "causes on a Status without causes" fail causes_match "$(jq -c 'del(.details.causes)' <<<"${sw}")" loose "x"
  # What the user sees.
  t "user view: kubectl's multi-cause text" pass user_view_ok "${multi}" Tenant "${c1}" "${c2}"
  t "user view: the single-cause text" pass user_view_ok "${one}" ServiceBlueprint "${M_BP_NAME}"
  t "user view: a re: pattern with its anchors dropped" pass user_view_ok "${multi}" Tenant 're:^spec\.features\[chat-bots\]: Invalid value: .+$'
  t "user view: a cause it does not hold" fail user_view_ok "${multi}" Tenant "$(m_unknown video.calls)"
  t "user view: another kind" fail user_view_ok "${multi}" ServiceBlueprint "${c1}"
  t "user view: an outage is not a refusal" fail user_view_ok "${down_wh}" Tenant
  t "user view: a success" fail user_view_ok 'tenant.tlm.quantaspace.com/e2e-probe created (server dry run)' Tenant
  # The response body, from stdout or from the -v=9 log.
  printf '%s\n' "${sw}" >"${TMP}/st.out"; : >"${TMP}/st.empty"
  t "status_json from stdout" pass status_by_webhook "$(status_json "${TMP}/st.out" "${TMP}/st.empty")" "${WH_TENANT}"
  t "status_json from the -v=9 log when stdout is text" pass status_by_webhook "$(status_json "${fx}/kubectl-v8-denial.err" "${fx}/kubectl-v8-denial.err")" "${WH_TENANT}"
  t "status_json from kubectl v1.37's multi-line klog value" pass status_by_webhook \
    "$(status_json "${TMP}/st.empty" "${fx}/kubectl-v8-v137-denial.err")" "${WH_TENANT}"
  t "status_json v1.37: the causes come through whole" pass causes_match "$(status_json "${TMP}/st.empty" "${fx}/kubectl-v8-v137-denial.err")" exact "${c1}" "${c2}"
  t "status_json v1.37 when stdout is kubectl's text, not JSON" pass status_by_webhook \
    "$(printf '%s\n' "${multi}" >"${TMP}/st.text"; status_json "${TMP}/st.text" "${fx}/kubectl-v8-v137-denial.err")" "${WH_TENANT}"
  printf 'I1213 21:49:43.605299 3147477 create.go:107] "Response Body" body=%s\n' "$(jq -c . "${fx}/status-webhook-denial.json" | jq -Rc .)" >"${TMP}/st.quoted"
  t "status_json from v1.37's one-line quoted klog value" pass causes_match "$(status_json "${TMP}/st.empty" "${TMP}/st.quoted")" exact "${c1}" "${c2}"
  t "status_json quoted: the webhook prefix survives the unquoting" pass status_by_webhook "$(status_json "${TMP}/st.empty" "${TMP}/st.quoted")" "${WH_TENANT}"
  t "m_dep_disabled: one dependent applies, several apply" pass test "$(m_dep_disabled n x | grep -c 'which applies')$(m_dep_disabled n 'x, y' | grep -c 'which apply ')" == 11
  t "status_json v1.37: a header with no body line gives nothing" pass test -z \
    "$(printf '%s\n' 'I1213 x create.go:107] "Response Body" body=<' >"${TMP}/st.cut"; status_json "${TMP}/st.empty" "${TMP}/st.cut")"
  t "status_json with neither" pass test -z "$(status_json "${TMP}/st.empty" "${TMP}/st.empty")"
  t "bp_merge keeps the blueprint and adds the field" pass jq -e '.kind=="ServiceBlueprint" and .spec.dependsOn==["Auth"] and .spec.target.kind=="E2eWidget" and .spec.valueMapping.tenantName=="tenant.name"' \
    <(bp_merge e2e-deps '{"spec":{"dependsOn":["Auth"]}}')
  t "re_escape makes a literal regex" pass grep -qxE "$(re_escape '/a(?=b).[x]|y')" <<<'/a(?=b).[x]|y'
  t "re_escape: the dot is no longer a wildcard" fail grep -qxE "$(re_escape 'a.b')" <<<'axb'
  # Text matching for allowed requests and warnings.
  t "denial_matches: brackets are literal, not a pattern" fail denial_matches 'spec.features[x]: Invalid value' 'spec.featuresx: Invalid value'
  t "denial_matches: re: pattern matches" pass denial_matches "already used by Tenant beta" "re:already used by Tenant (alpha|beta)$"
  t "denial_matches: re: pattern misses" fail denial_matches "already used by Tenant gamma" "re:already used by Tenant (alpha|beta)$"
  t "denial_matches with no pattern" pass denial_matches "anything"

  # The test data itself: our blueprint name lists must be right, or the name checks prove nothing.
  local nm bad=0
  for nm in "${BP_NAMES_DENIED[@]}"; do bp_name_ok "${nm}" && bad=1; done
  t "blueprint names: no name we expect denied matches the pattern" pass test "${bad}" -eq 0
  bad=0
  for nm in "${BP_NAMES_ACCEPTED[@]}" auth messaging notification postgres redis workspace echo e2e-cycle-a e2e-subscription-only \
    e2e-selected e2e-needs-notification e2e-labelled-needs-notification e2e-optin-dep e2e-needs-optin e2e-needs-subscription \
    e2e-needs-selected e2e-param-types e2e-bounded e2e-plan-drop; do bp_name_ok "${nm}" || bad=1; done
  t "blueprint names: every name we expect accepted, and every fixture name, matches" pass test "${bad}" -eq 0
  t "blueprint names: the 63- and 64-character names have those lengths" pass test "${#NAME63}${#NAME64}" == 6364
  t "blueprint names: video2 is accepted (the other half of the video-2 pair)" pass bp_name_ok video2
  bad=0
  for f in "${ROOT}"/hack/e2e/blueprint-*.yaml; do
    for nm in $(yaml_names "${f}"); do bp_name_ok "${nm}" || bad=1; done
  done
  t "blueprint names: every blueprint name in hack/e2e/blueprint-*.yaml matches" pass test "${bad}" -eq 0

  # The webhook configuration rule, on a fixture shaped as the operator ships it, and on one mutation per field.
  vwc="${fx}/validating-webhook-configuration.json"
  shape() { jq -e --arg name "${WH_TENANT}" --arg path "${WH_TENANT_PATH}" --arg res tenants --arg svc "${WH_SERVICE}" --arg ns "${OP_NS}" "${JQ_WEBHOOK_SHAPE}" "$1"; }
  t "webhook shape: the shipped Tenant webhook" pass shape "${vwc}"
  t "webhook shape: the shipped blueprint webhook" pass jq -e --arg name "${WH_BLUEPRINT}" --arg path "${WH_BLUEPRINT_PATH}" --arg res serviceblueprints --arg svc "${WH_SERVICE}" --arg ns "${OP_NS}" "${JQ_WEBHOOK_SHAPE}" "${vwc}"
  local m
  for m in '.webhooks[0].rules[0].operations+=["DELETE"]|DELETE in operations' \
    '.webhooks[0].rules[0].resources=["tenants","tenants/status"]|tenants/status in resources' \
    '.webhooks[0].failurePolicy="Ignore"|failurePolicy Ignore' '.webhooks[0].sideEffects="Some"|sideEffects Some' \
    '.webhooks[0].timeoutSeconds=30|timeoutSeconds 30' '.webhooks[0].clientConfig.caBundle=""|an empty caBundle' \
    '.webhooks[0].objectSelector={matchLabels:{"skip":"no"}}|an objectSelector' '.webhooks[0].clientConfig.service.path="/x"|another path' \
    '.webhooks[0].admissionReviewVersions=["v1","v1beta1"]|v1beta1 accepted too' '.webhooks|=map(select(.name!="'"${WH_TENANT}"'"))|no Tenant webhook'; do
    t "webhook shape: ${m#*|}" fail shape <(jq "${m%%|*}" "${vwc}")
  done

  # Objects being deleted skip both webhooks.
  t "matchConditions: both webhooks skip objects being deleted" pass jq -e "${JQ_SKIPS_DELETING}" "${vwc}"
  t "matchConditions: one webhook without it" fail jq -e "${JQ_SKIPS_DELETING}" <(jq 'del(.webhooks[1].matchConditions)' "${vwc}")
  t "matchConditions: a condition on something else" fail jq -e "${JQ_SKIPS_DELETING}" \
    <(jq '.webhooks[0].matchConditions=[{"name":"x","expression":"has(object.metadata.labels)"}]' "${vwc}")
  t "matchConditions: the opposite condition (only objects being deleted)" fail jq -e "${JQ_SKIPS_DELETING}" \
    <(jq '.webhooks[0].matchConditions[0].expression="has(object.metadata.deletionTimestamp)"' "${vwc}")

  # wh_cleanup: background processes and their children die, the configuration comes back, held Tenants are
  # released. kubectl is a stub that logs what it was asked.
  local saved_k_log="${TMP}/st-k.log" pids p
  : >"${saved_k_log}"
  kubectl() { echo "$*" >>"${TMP}/st-k.log"; [[ "$*" == *"get tenants"* ]] && echo '{"items":[{"metadata":{"name":"e2e-outage-held","finalizers":["'"${HOLD_FINALIZER}"'"]}}]}'; return 0; }
  (sleep 30 & echo $! >"${TMP}/st-child.pid"; wait) & SAMPLER_PID=$!
  for p in 1 2 3 4 5 6 7 8 9 10; do [[ -s "${TMP}/st-child.pid" ]] && break; sleep 0.1; done
  sleep 30 & WATCH_PID=$!
  (exec sleep 30) & PF_PID=$!
  pids="${SAMPLER_PID} ${WATCH_PID} ${PF_PID}"
  echo '{"kind":"ValidatingWebhookConfiguration"}' >"${WEBHOOK_BACKUP}"
  WEBHOOK_REMOVED=1 HELD_TENANTS=1
  wh_cleanup 2>/dev/null
  unset -f kubectl
  local alive=0
  for p in ${pids}; do kill -0 "${p}" 2>/dev/null && alive=1; done
  t "wh_cleanup: the watch, the sampler and the port-forward are gone" pass test "${alive}" -eq 0
  t "wh_cleanup: the sampler's child (its in-flight kubectl) is gone too" fail kill -0 "$(cat "${TMP}/st-child.pid")"
  kill "$(cat "${TMP}/st-child.pid")" 2>/dev/null; rm -f "${TMP}/st-child.pid"
  t "wh_cleanup: the webhook configuration is created again" pass grep -q "create -f ${WEBHOOK_BACKUP}" "${saved_k_log}"
  t "wh_cleanup: the held Tenant is released" pass grep -q 'patch tenant e2e-outage-held --type=json' "${saved_k_log}"
  t "wh_cleanup: state reset" pass test "${WEBHOOK_REMOVED}${HELD_TENANTS}${SAMPLER_PID}${WATCH_PID}${PF_PID}" == 00
  : >"${saved_k_log}"
  kubectl() { echo "$*" >>"${TMP}/st-k.log"; return 0; }
  wh_cleanup 2>/dev/null
  unset -f kubectl
  t "wh_cleanup with nothing to undo touches nothing" fail grep -q . "${saved_k_log}"
  rm -f "${WEBHOOK_BACKUP}"

  # The conflict rules on a loser fixture, its holder variant and their mutations.
  local loser="${fx}/tenant-conflict.json" msg
  msg="$(m_conflict shared alpha)"
  lose() { jq -e --arg sub shared --arg msg "$2" "${JQ_LOSER}" "$1"; }
  hold() { jq -e --arg host "shared.${ROOT_DOMAIN}" "${JQ_HOLDER}" "$1"; }
  t "loser: SubdomainConflict, Degraded, empty URL" pass lose "${loser}" "${msg}"
  t "loser: the message names another holder" fail lose "${loser}" "$(m_conflict shared gamma)"
  t "loser: a URL is set" fail lose <(jq --arg u "https://shared.${ROOT_DOMAIN}" '.status.url=$u' "${loser}") "${msg}"
  t "loser: phase Provisioning" fail lose <(jq '.status.phase="Provisioning"' "${loser}") "${msg}"
  t "loser: another reason" fail lose <(jq '(.status.conditions[]|select(.type=="IngressReady")).reason="RouteNotAccepted"' "${loser}") "${msg}"
  t "loser: TenantReady True" fail lose <(jq '(.status.conditions[]|select(.type=="TenantReady")).status="True"' "${loser}") "${msg}"
  t "holder: the loser fixture is no holder" fail hold "${loser}"
  t "holder: IngressReady True and the URL set" pass hold <(jq --arg u "https://shared.${ROOT_DOMAIN}" \
    '.status.url=$u|.status.phase="Ready"|(.status.conditions[]|select(.type=="IngressReady"))|=(.status="True"|.reason="Accepted")' "${loser}")
  t "holder: the URL of another host" fail hold <(jq --arg u "https://other.${ROOT_DOMAIN}" \
    '.status.url=$u|(.status.conditions[]|select(.type=="IngressReady"))|=(.status="True"|.reason="Accepted")' "${loser}")

  # Route samples: one owner; a loser's route removed in time; kept too long; still there at the end.
  local s="${TMP}/st-samples" h="shared.${ROOT_DOMAIN}"
  printf '%s\n' "100 tenant-alpha auth ${h}" "100 --" "101 tenant-alpha auth ${h}" "101 --" >"${s}.ok"
  printf '%s\n' "100 tenant-beta auth ${h}" "100 --" "130 tenant-beta auth ${h}" "130 tenant-alpha auth ${h}" "130 --" "131 tenant-alpha auth ${h}" "131 --" >"${s}.short"
  printf '%s\n' "100 tenant-beta auth ${h}" "100 --" "190 tenant-beta auth ${h}" "190 --" "191 tenant-alpha auth ${h}" "191 --" >"${s}.long"
  printf '%s\n' "100 tenant-alpha auth ${h}" "100 --" "101 tenant-beta auth other.example.test,${h}" "101 --" >"${s}.end"
  t "route samples: only the owner carries the host" pass route_samples_ok "${s}.ok" "${h}" tenant-alpha 60
  t "route samples: another namespace for 30s, then gone" pass route_samples_ok "${s}.short" "${h}" tenant-alpha 60
  t "route samples: another namespace for 90s" fail route_samples_ok "${s}.long" "${h}" tenant-alpha 60
  t "route samples: another namespace in the last sample (second hostname)" fail route_samples_ok "${s}.end" "${h}" tenant-alpha 60

  # Metrics arithmetic.
  t "counter_rose 3 -> 5 by 2" pass counter_rose 3 5 2
  t "counter_rose 3 -> 4 by 2" fail counter_rose 3 4 2
  t "counter_rose with an empty after" fail counter_rose 3 "" 1
  t "counter_rose from a missing series (0)" pass counter_rose 0 1 1
  t "counter_same: an unread value equals nothing" fail counter_same "" ""
  # login_count on what a gate run's traffic 50 met: Prometheus had stalled for 15 minutes, no scrape of tenant-acme
  # came after the baseline time, and the query answered no series for a counter at 12 (it read 0, then 15).
  lc_stub() { # <scraped_after status> <promq answer>: login_count acme 1797909056 with Prometheus stubbed
    (
      LC_SCRAPED="$1" LC_ANSWER="$2" PROM_FRESH_S=0 EV=/dev/null
      scraped_after() { return "${LC_SCRAPED}"; }
      promq() { printf '%s\n' "${LC_ANSWER}"; }
      login_count acme 1797909056
    )
  }
  local none='{"status":"success","data":{"resultType":"vector","result":[]}}'
  local twelve='{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1797909056,"12"]}]}}'
  t "login_count: no scrape after the time and no series (a stalled Prometheus) is not read as 0" fail lc_stub 1 "${none}"
  t "login_count: no scrape after the time, the series still there, is not read either" fail lc_stub 1 "${twelve}"
  t "login_count: a scrape after the time, the counter at 12" pass test "$(lc_stub 0 "${twelve}" 2>/dev/null)" == 12
  t "login_count: a scrape after the time and no series is 0 (no such answer yet)" pass test "$(lc_stub 0 "${none}" 2>/dev/null)" == 0
  unset -f lc_stub
  out="$(denials_missing $'Tenant/T-email 2\nTenant/T-dependency 4' $'Tenant/T-email 3\nTenant/T-dependency 4\nServiceBlueprint/B-path 1' \
    $'Tenant/T-email 1\nTenant/T-dependency 2\nServiceBlueprint/B-path 1')"
  t "denials_missing names the rule that did not move, and only it" pass test "${out%% *}" == Tenant/T-dependency
  out="$(denials_missing "" $'Tenant/T-email 1' $'Tenant/T-email 1')"
  t "denials_missing: a series new since the baseline counts" pass test -z "${out}"
  t "value_of a missing key is 0" pass test "$(value_of Tenant/x $'Tenant/y 3')" == 0
  t "metrics target: https and up" pass jq -e --arg job "${WH_METRICS_JOB}" --arg ns "${OP_NS}" "${JQ_METRICS_TARGET}" \
    <(jq -n --arg j "${WH_METRICS_JOB}" --arg ns "${OP_NS}" '{data:{activeTargets:[{labels:{job:$j,namespace:$ns},scrapeUrl:"https://10.0.0.1:8443/metrics",health:"up"}]}}')
  t "metrics target: plain http" fail jq -e --arg job "${WH_METRICS_JOB}" --arg ns "${OP_NS}" "${JQ_METRICS_TARGET}" \
    <(jq -n --arg j "${WH_METRICS_JOB}" --arg ns "${OP_NS}" '{data:{activeTargets:[{labels:{job:$j,namespace:$ns},scrapeUrl:"http://10.0.0.1:8443/metrics",health:"up"}]}}')
  t "metrics target: none for the job" fail jq -e --arg job "${WH_METRICS_JOB}" --arg ns "${OP_NS}" "${JQ_METRICS_TARGET}" <(echo '{"data":{"activeTargets":[]}}')

  # Logs: the denial line shape, and the personal-data scan, which must print positions only.
  local dl="${fx}/denial-log.jsonl"
  t "denial line: a Tenant line with tenant" pass jq -e "${JQ_DENIAL_LINE}" <(sed -n 1p "${dl}")
  t "denial line: a blueprint line" pass jq -e "${JQ_DENIAL_LINE}" <(sed -n 2p "${dl}")
  t "denial line: a Tenant line without tenant" fail jq -e "${JQ_DENIAL_LINE}" <(sed -n 3p "${dl}")
  t "denial line: empty reasons" fail jq -e "${JQ_DENIAL_LINE}" <(sed -n 4p "${dl}")
  printf '%s\n' '{"msg":"denied","tenant":"acme","reasons":["T-email"]}' 'sigs.k8s.io/controller-runtime@v0.25.0/pkg/x.go:12' >"${TMP}/st-log.clean"
  printf '%s\n' 'ok' '{"msg":"denied","email":"admin@acme.example.com"}' 'admin Ada x' >"${TMP}/st-log.dirty"
  t "pii_scan on a clean log (tenant names, module@version)" pass test -z "$(pii_scan "${TMP}/st-log.clean")"
  t "pii_scan finds the email and the name, as file:line" pass test "$(pii_scan "${TMP}/st-log.dirty" | sed 's#.*/##' | tr '\n' ' ')" == "st-log.dirty:2 st-log.dirty:3 "
  t "pii_scan never prints the line" fail grep -q example <(pii_scan "${TMP}/st-log.dirty")
  printf '%s\n' "\$ grep -ciE 'password|token|@example\\.com|Lovelace|Doe' 53-operator.log" 'PASS [webhooks 53] no admin name (Ada|Lovelace) in the log' >"${TMP}/st-ev.ours"
  printf '%s\n' 'PASS [webhooks 1] fine' '  email: admin@acme.example.com' >"${TMP}/st-ev.data"
  t "pii_scan skips our recorded commands and verdict titles" pass test -z "$(pii_scan "${TMP}/st-ev.ours")"
  t "pii_scan still finds data lines in evidence" pass test "$(pii_scan "${TMP}/st-ev.data" | sed 's#.*:##')" == 2
  t "redact_pii hides emails, odd ones included" pass test "$(printf '%s' 'a .admin@example..com b admin.@x.example.com c a@[1.2.3.4]' | redact_pii)" == 'a <email> b <email> c <email>'
  t "redact_pii hides admin names, not other words" pass test "$(printf '%s' 'Ada Lovelace Adapter' | redact_pii)" == '<name> <name> Adapter'
  t "JQ_REDACT hides spec.admin" fail grep -q Quillfeather <(tenant_new x y | jq -c "${JQ_REDACT}")

  # Manifests and requests.
  out="$(merge_doc '{"spec":{"features":{"auth":{"enabled":true},"redis":{"enabled":true}},"plan":"free"}}' '{"spec":{"features":{"auth":{"enabled":false}}}}')"
  t "merge_doc changes one key and keeps its siblings" pass jq -e '.spec.features=={"auth":{"enabled":false},"redis":{"enabled":true}} and .spec.plan=="free"' <<<"${out}"
  MINIMAL_FEATURES='{"auth":{"enabled":false}}'
  t "tenant_new: a minimal Tenant with the e2e label" pass jq -e --arg l "${E2E_LABEL}" '.metadata.labels[$l]=="true" and .spec.features=={"auth":{"enabled":false}} and .spec.subdomain=="s"' \
    <(tenant_new n s '.spec.features=$min')
  MINIMAL_FEATURES='{}'
  t "bp_new names the blueprint and keeps it optIn" pass jq -e '.metadata.name=="e2e-x" and .spec.defaultEnablement=="optIn"' <(bp_new e2e-x)
  t "same_second on equal timestamps" pass same_second 2026-12-13T10:00:01Z 2026-12-13T10:00:01Z
  t "same_second on different seconds" fail same_second 2026-12-13T10:00:01Z 2026-12-13T10:00:02Z
  t "same_second on empty timestamps" fail same_second "" ""

  # deny_create, deny_update and expect_allowed against a stub kubectl, so the whole verdict path runs offline: a
  # --raw request gets the -v=9 log of ST_BODY, anything else prints ST_TEXT. Both exit ST_EXIT.
  local saved_ev="${EV}" saved_cur="${CUR}" saved_m="${M}"
  EV=/dev/null CUR=st7 FILE_PASS[st7]=0 FILE_FAIL[st7]=0 M="${TMP}/st-m"
  mkdir -p "${M}"; echo '{}' >"${M}/x.json"
  kubectl() {
    local a raw=0
    for a in "$@"; do [[ "${a}" == --raw ]] && raw=1; [[ "${a}" == get ]] && { echo '{"kind":"Tenant","metadata":{"name":"bravo"}}'; return 0; }; done
    if [[ "${raw}" -eq 1 ]]; then printf 'I1213 request.go:1351] Response Body: %s\n' "${ST_BODY}" >&2; else printf '%s\n' "${ST_TEXT}"; fi
    return "${ST_EXIT}"
  }
  ST_BODY="${sw}" ST_TEXT="${multi}" ST_EXIT=1
  t "deny_create: webhook Status and kubectl's text" pass deny_create st tenant T-feature-unknown x tenants x.json "${c1}" "${c2}"
  t "deny_create counted the denial" pass test "${DENIED[Tenant/T-feature-unknown]:-0}" -ge 1
  t "deny_update: webhook Status and kubectl's text" pass deny_update st tenant T-dependency x tenants bravo '.' 'k patch tenant bravo' "${c1}" "${c2}"
  t "deny_create: the schema's Status where the webhook's is expected" fail \
    env_run ST_BODY="${sc}" ST_TEXT="${one}" -- deny_create st tenant - x serviceblueprints x.json "${M_BP_NAME}"
  t "deny_create: the webhook's Status where the schema's is expected" fail deny_create st schema - x tenants x.json "${c1}"
  t "deny_create: schema Status and text" pass env_run ST_BODY="${sc}" ST_TEXT="${one}" -- deny_create st schema - x serviceblueprints x.json "${M_BP_NAME}"
  t "deny_create: an outage" fail env_run ST_BODY="${so}" ST_TEXT="${down_wh}" -- deny_create st tenant - x tenants x.json "${c1}"
  t "deny_create: the request succeeded" fail env_run ST_BODY="${ok_obj}" ST_TEXT='created (server dry run)' ST_EXIT=0 -- deny_create st tenant - x tenants x.json "${c1}"
  ST="${sw}" ST_RC=1
  t "verdict_status: the webhook's Status with a failed exit" pass verdict_status st tenant - x "${c1}" "${c2}"
  ST_RC=0
  t "verdict_status: the same Status but kubectl exited 0" fail verdict_status st tenant - x "${c1}" "${c2}"
  t "deny_create: right Status, but kubectl's text lacks a cause" fail env_run ST_TEXT='The Tenant "e2e-probe" is invalid: x' -- deny_create st tenant T-x x tenants x.json "${c1}" "${c2}"
  ST_TEXT='tenant.tlm.quantaspace.com/x created (server dry run)' ST_EXIT=0
  t "expect_allowed on success" pass expect_allowed st x 'k create -f x'
  t "expect_allowed when a warning is required and missing" fail expect_allowed st x 'k create -f x' 'Warning:'
  ST_TEXT="${multi}" ST_EXIT=0
  t "expect_allowed on output that holds a refusal" fail expect_allowed st x 'k create -f x'
  unset -f kubectl
  DENIED=() DENIED_REQ=()
  EV="${saved_ev}" CUR="${saved_cur}" M="${saved_m}"

  # RBAC: the operator's ClusterRole and its Role in tlm-system, read from config/tenant/rbac/role.yaml, grant
  # nothing on Secrets, certificates, issuers or webhook configurations.
  local roles role
  roles="$(python3 -I -c 'import sys,json,yaml; print(json.dumps([d for d in yaml.safe_load_all(open(sys.argv[1])) if d]))' "${ROOT}/config/tenant/rbac/role.yaml")"
  role="$(jq -c '.[]|select(.kind=="ClusterRole")' <<<"${roles}")"
  t "role.yaml holds one ClusterRole and one Role" pass jq -e 'map(.kind)|sort==["ClusterRole","Role"]' <<<"${roles}"
  t "rbac_clean: the operator's ClusterRole" pass rbac_clean "${role}"
  t "rbac_clean: the operator's Role" pass rbac_clean "$(jq -c '.[]|select(.kind=="Role")' <<<"${roles}")"
  t "rbac_clean: secrets get added" fail rbac_clean "$(jq -c '.rules+=[{apiGroups:[""],resources:["secrets"],verbs:["get"]}]' <<<"${role}")"
  t "rbac_clean: webhook configuration patch added" fail rbac_clean \
    "$(jq -c '.rules+=[{apiGroups:["admissionregistration.k8s.io"],resources:["validatingwebhookconfigurations"],verbs:["patch"]}]' <<<"${role}")"
  t "rbac_clean: a role with no rules" fail rbac_clean '{"rules":[]}'

  wh_mutation_check
}

# env_run NAME=value ... -- <command ...>: the command with those globals set for its run only (self-tests).
env_run() {
  local kv name saved=()
  while [[ "$1" != -- ]]; do kv="$1" name="${1%%=*}"; saved+=("${name}=${!name}"); printf -v "${name}" '%s' "${kv#*=}"; shift; done
  shift
  "$@"; local rc=$?
  for kv in "${saved[@]}"; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
  return "${rc}"
}

yaml_names() { python3 -I -c 'import sys,yaml; [print(d["metadata"]["name"]) for d in yaml.safe_load_all(open(sys.argv[1])) if d]' "$1"; }

# wh_mutation_check: each mutant is a plausible bug in a matcher. The tests above must catch it (at least one of
# the mutant's cases flips), or the self-test fails.
wh_mutation_check() {
  local killed so
  so="$(jq -c . "${ROOT}/hack/e2e/selftest/status-outage.json")"
  killed="$(
    JQ_ST_WEBHOOK='.kind=="Status" and ((.message // "")|contains($wh))'   # mutant: any mention of the webhook
    status_by_webhook "${so}" "${WH_TENANT}" && echo killed
  )"
  t "mutant status_by_webhook (any mention counts) is killed by the outage case" pass test "${killed}" == killed
  killed="$(
    causes_match() {   # mutant: each pattern a substring of some cause, and no count
      local st="$1" p; shift 2
      for p in "$@"; do jq -r '.details.causes[]|"\(.field): \(.message)"' <<<"${st}" | grep -qF -- "${p}" || return 1; done
    }
    causes_match "$(jq -c . "${ROOT}/hack/e2e/selftest/status-webhook-denial.json")" exact "$(m_unknown chat-bots)" && echo killed
  )"
  t "mutant causes_match (substring of the Status, no count) is killed by the one-of-two case" pass test "${killed}" == killed
  killed="$(
    JQ_LOSER="${JQ_LOSER/ and ((.status.url \/\/ \"\")==\"\")/}"   # mutant: forget the empty URL
    jq -e --arg sub shared --arg msg "$(m_conflict shared alpha)" "${JQ_LOSER}" \
      <(jq --arg u "https://shared.${ROOT_DOMAIN}" '.status.url=$u' "${ROOT}/hack/e2e/selftest/tenant-conflict.json") >/dev/null && echo killed
  )"
  t "mutant JQ_LOSER (URL not checked) is killed by the URL-set case" pass test "${killed}" == killed
  killed="$(
    route_samples_ok() { return 0; }   # mutant: the analysis always passes
    route_samples_ok "${TMP}/st-samples.long" "shared.${ROOT_DOMAIN}" tenant-alpha 60 && echo killed
  )"
  t "mutant route_samples_ok (always true) is killed by the 90s case" pass test "${killed}" == killed
  killed="$(
    denial_matches() { local text="$1" p; shift; for p in "$@"; do grep -qE -- "${p#re:}" <<<"${text}" || return 1; done; }  # mutant: patterns as regexes
    denial_matches 'spec.featuresx: Invalid value' 'spec.features[x]: Invalid value' && echo killed
  )"
  t "mutant denial_matches (fixed strings read as regexes) is killed by the brackets case" pass test "${killed}" == killed
}
