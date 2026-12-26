# shellcheck shell=bash
# Copyright 2026 The TLM Authors
# SPDX-License-Identifier: Apache-2.0
#
# The "bootstrap" group of hack/tenant-e2e.sh (bootstrap 6 to 57): the tenant admin's bootstrap. The operator
# generates the auth JWT Secret, provisions the admin through auth's onboarding hook, has notification send the
# welcome email with a one-time setup link, and records each step in the Tenant's status. The admin follows the
# link and sets a password. We also check resends, a mail outage, the network policies for mail and for the
# operator's calls, the frozen spec.admin, RBAC, metrics, traces and the quiet period. tenant-e2e.sh sources this
# file after its own helpers and webhooks.sh (k, cmd, note, check, wait_until, ev_open, gw, promq, tempo, doc,
# deny_update, ...), so nothing here runs on its own. The group runs after the tenant and webhook groups, because
# it changes the admin state of the Tenants it creates.
#
# Hook paths, ports, the setup path, the generated Secret and the mail-sending blueprints are read from the stored
# ServiceBlueprints (bs_setup), so the checks follow the catalog; the rest are the constants below.
#
# Hygiene, on top of tenant-e2e.sh's and webhooks.sh's:
# - Every value we must never show (setup tokens, test passwords, JWT_SECRET values, the admin emails and names)
#   is registered in BS_VALUES, a mode 0600 file in the private TMP. Every line we write to the evidence passes
#   through bs_redact, which replaces each registered value: a token by its first 6 characters and its length,
#   anything else by a placeholder. Recorded commands name files and placeholders, never the values.
# - We read the auth-jwt Secret's value only through a pipe into wc, sha256sum and grep, and into BS_VALUES for the
#   leak greps. We read tlm-admin-invite for its keys, and its setupURL value only to check its form. Helm release
#   values and tenant service logs are read into TMP and grepped; only file:line positions and counts are shown.
# - Every background process (the Tenant watch, the Mailpit port-forward) and every cluster change (the operator's
#   --gateway-address patch, Mailpit scaled to 0, probe pods) is undone by bs_cleanup from the EXIT trap.

BS_LABEL=e2e.tlm.quantaspace.com/bootstrap
PROBE_LABEL=e2e.tlm.quantaspace.com/probe
PROBE_GATE=e2e.tlm.quantaspace.com/never-ready   # a readiness gate nothing sets (the operator-labelled control pod)
PROBE_CONNECT_S="${E2E_PROBE_CONNECT_S:-20}"     # connect limit for every policy probe; Calico needs a few seconds
OP_POD_LABEL_KEY="${OP_SELECTOR%%=*}" OP_POD_LABEL_VALUE="${OP_SELECTOR#*=}"
TOUCH_LABEL=e2e.tlm.quantaspace.com/touch
POKE_ANNOTATION=e2e.tlm.quantaspace.com/poke
MAIL_NS=platform-mail
MAIL_DEPLOY=mailpit
MAIL_SVC=mailpit
MAIL_HOST="mailpit.${MAIL_NS}.svc.cluster.local"
MAIL_SMTP_PORT=1025
MAIL_UI_PORT=8025
MAIL_POD_SELECTOR=app.kubernetes.io/name=mailpit
SVC_LABEL=tlm.quantaspace.com/service
INVITE_SECRET=tlm-admin-invite
INVITE_KEY=setupURL
EGRESS_NP=allow-egress-platform-mail
OPACCESS_NP=allow-from-tenant-operator
OP_ROLEBINDING=tlm-tenant-operator
SECRETS_ROLE=tlm-tenant-operator-tenant-secrets
OP_SA_USER=system:serviceaccount:tlm-system:tlm-tenant-operator
ENS_DEPLOY=tlm-extended-namespace-operator
ENS_SA_USER=system:serviceaccount:tlm-system:tlm-extended-namespace-operator
RESEND_ANNOTATION=tlm.quantaspace.com/resend-invite
PG_CLUSTER=postgres-db
NEXUS_OPERATORS_NS=nexus-system
PRODUCT_NAME="${E2E_PRODUCT_NAME:-Nexus}"           # the notification chart's productName
LINK_FORM="${E2E_SETUP_LINK_FORM:-query}"          # query, or fragment if auth's link carries the token there
ACTIVATION_SECONDS="${E2E_ACTIVATION_SECONDS:-60}"  # bootstrap 26: the least we wait, see activation_limit
RECONCILE_SETTLE="${E2E_RECONCILE_SETTLE_SECONDS:-20}"
POLL_FLAT_SECONDS="${E2E_POLL_FLAT_SECONDS:-90}"    # bootstrap 26: longer than the 30s minimum poll interval, twice
BOOTSTRAP_TIMEOUT="${E2E_BOOTSTRAP_TIMEOUT:-420}"   # a retried step backs off up to 5 minutes
SETUP_TTL=259200                                    # 72h (bootstrap 22)
SETUP_TTL_SLACK=60
CSP_WANT="default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"   # the setup page's policy
M_FROZEN="spec.admin: Forbidden: the admin was provisioned from these values and can't change; contact the tenant's admin to change their profile"
M_FIELDS="fields may not override TLM's request fields"
M_TLM_SECRET="Secret names starting with tlm- are reserved"
# Refusals whose wording the operator may still change, so these match loosely ("re:" EREs
# that some field cause must match) and can be overridden. The spec.admin CEL message is read from the Tenant CRD.
RESERVED_NAMES=(tlm-anything default otel-collector)       # reserved blueprint and ExtendedNamespace service names
M_RESERVED="${E2E_M_RESERVED:-re:reserved}"
M_TLS_SECRET="${E2E_M_TLS_SECRET:-re:-tls}"
OP_CLIENT_ID="${E2E_OP_CLIENT_ID:-tlm-tenant-operator.tlm-system.svc}"   # the operator's client cert DNS SAN
OP_CLIENT_CERT=tlm-tenant-operator-client
CLIENT_CERT_BP="${E2E_CLIENT_CERT_BP:-workspace}"   # a tenant service whose own platform-ca cert we present to the hooks
SVC_TLS_DIR=/etc/nexus/tls                          # where the nexus charts mount <blueprint>-tls
# bootstrap 8: label (the default) touches a label to start a reconcile; the Tenant controller's predicate ignores annotation
# changes, so an annotation would not. requeue touches nothing and waits up to 6 minutes for the 5 minute requeue.
AC8_TRIGGER="${E2E_AC8_TRIGGER:-label}"
ENS_RESERVED="" ENS_RESERVED_CREATED=0
m_setup_path() { printf "spec.onboarding.provisionAdmin.setupPath: Invalid value: \"%s\": must be one of this blueprint's Exact ingress paths, because the setup link goes through the tenant route" "$1"; }

# The Tenants of this group. delta (free) and kilo (subscription) are full Tenants; the case Tenants provision only
# auth, postgres, notification and redis, which notification depends on (golf only auth and postgres), to stay inside a
# small kind node.
B_FREE=delta B_SUB=kilo B_SMOKE=foxtrot B_NOINV=golf B_OUT=hotel
BS_TENANTS=("${B_FREE}" "${B_SUB}" "${B_SMOKE}" "${B_NOINV}" "${B_OUT}")
declare -A BS_FIRST=([delta]=Odessa [kilo]=Bertram [foxtrot]=Imelda [golf]=Lucan [hotel]=Philippa)
declare -A BS_LAST=([delta]=Thornquist [kilo]=Vexley [foxtrot]=Crayshaw [golf]=Wexmoor [hotel]=Quenby)
BS_MIN_FEATURES='{"messaging":{"enabled":false},"realtime-gateway":{"enabled":false},"workspace":{"enabled":false}}'
PII_NAMES="${PII_NAMES}|Odessa|Thornquist|Bertram|Vexley|Imelda|Crayshaw|Lucan|Wexmoor|Philippa|Quenby"

# What bs_setup reads from the blueprints. The defaults are the default catalog's values, for --self-test.
HOOK_PROVISION_BP=auth HOOK_PROVISION_PATH=/users HOOK_PORT=8443 SETUP_PATH=/setup
HOOK_INVITE_BP=notification HOOK_INVITE_PATH=/welcome HOOK_STATUS_PATH=/users/status
GEN_BP=auth GEN_SECRET=auth-jwt GEN_KEY=JWT_SECRET
MAIL_BPS=(notification)

BS_RUN_ID=""
BS_VALUES="${TMP}/bs-values"     # "<kind>\t<value>" lines: token, password, jwt, jwt64, email, name. Never in evidence.
BS_LOGS="${TMP}/bs-logs"         # service, operator, Envoy and Mailpit logs for the leak greps
TL_RAW="${TMP}/bs-tenant-watch.json"
MP_PF_PID="" MP_PORT=""
BS_WATCH_PID=""
BS_T0=0     # when bs_setup started: the bootstrap 13, 35, 49 counters must rise after it (prom_increase)
IDEM_T0=0   # the idempotency baseline (bs_idempotency)
GATEWAY_PATCHED=0
OP_ARGS_BACKUP="${TMP}/bs-operator-args.json"
MAIL_SCALED_DOWN=0 MAIL_REPLICAS=1
DEBUG_PODS=()                    # "<namespace>/<name>" of probe pods we created
BOOTSTRAP_RAN=0
RESEND_V1="" RESEND_V2=""
declare -A BS_DOC=()             # tenant -> the manifest we applied
declare -A BS_TOK=()             # tenant -> the private file holding its current setup token

# ---------------------------------------------------------------------------------------------------
# Values we must not show, and the redaction every bootstrap evidence line goes through (covered by --self-test)

bs_admin_email() { printf '%s-admin-%s@example.com' "$1" "${BS_RUN_ID:-run}"; }

bs_admin_json() { jq -cn --arg f "${BS_FIRST[$1]}" --arg l "${BS_LAST[$1]}" --arg e "$(bs_admin_email "$1")" '{firstName:$f,lastName:$l,email:$e}'; }

# bs_remember <kind> <value>: registers a value for bs_redact and leak_scan. Kinds: token, password, jwt, jwt64
# (matched exactly), email (any case) and name (any case, as a whole word in leak_scan).
bs_remember() {
  [[ -n "$2" && "$2" != *$'\t'* && "$2" != *$'\n'* ]] || return 1
  touch "${BS_VALUES}" && chmod 600 "${BS_VALUES}"
  grep -qxF -- "$1"$'\t'"$2" "${BS_VALUES}" || printf '%s\t%s\n' "$1" "$2" >>"${BS_VALUES}"
}

tok_show() { printf '%s...(%s)' "${1:0:6}" "${#1}"; }   # a token as its first 6 characters and its length

# bs_redact < text: every registered value replaced (longest first, every occurrence), then redact_pii.
bs_redact() {
  local reg="${TMP}/bs-redact-order"
  if [[ -s "${BS_VALUES}" ]]; then awk -F'\t' '{ print length($2) "\t" $0 }' "${BS_VALUES}" | sort -t$'\t' -k1,1rn | cut -f2- >"${reg}"; else : >"${reg}"; fi
  awk -v reg="${reg}" '
    BEGIN {
      while ((getline l < reg) > 0) {
        t = index(l, "\t"); if (t < 2) continue
        k = substr(l, 1, t - 1); v = substr(l, t + 1); if (v == "") continue
        n++; kind[n] = k; val[n] = v; low[n] = tolower(v); ci[n] = (k == "email" || k == "name")
        if (k == "token") mask[n] = substr(v, 1, 6) "...(" length(v) ")"; else mask[n] = "<" k ">"
      }
    }
    {
      line = $0
      for (i = 1; i <= n; i++) {
        out = ""; s = line
        while (1) {
          p = ci[i] ? index(tolower(s), low[i]) : index(s, val[i]); if (!p) break
          e = p + length(val[i])
          if (kind[i] == "name") {   # names only as whole words, as redact_pii does
            before = (p > 1) ? substr(s, p - 1, 1) : substr(out, length(out), 1)
            if (before ~ /[A-Za-z0-9]/ || substr(s, e, 1) ~ /[A-Za-z0-9]/) { out = out substr(s, 1, e - 1); s = substr(s, e); continue }
          }
          out = out substr(s, 1, p - 1) mask[i]; s = substr(s, e)
        }
        line = out s
      }
      print line
    }' | redact_pii
}

bs_note() { printf '%s\n' "$*" | bs_redact | tee -a "${EV}"; }

# bs_cmd "<shell text>": cmd with the recorded text and the output both redacted.
bs_cmd() {
  printf '$ %s\n' "$1" | bs_redact | tee -a "${EV}"
  eval "$1" 2>&1 | bs_redact | tee -a "${EV}"
  return "${PIPESTATUS[0]}"
}

bs_check() { check "$1" "$2" "$3" "$(printf '%s' "${4:-}" | bs_redact)"; }

# leak_scan <file ...>: "file:line kind" for every line holding a registered value; never the line or the value.
# Secrets count anywhere. Emails and names skip our own recorded commands and verdict titles, as pii_scan does.
leak_scan() {
  local kind pat="${TMP}/bs-leak-patterns" opts
  [[ -s "${BS_VALUES}" ]] || return 0
  for kind in $(cut -f1 "${BS_VALUES}" | sort -u); do
    awk -F'\t' -v k="${kind}" '$1 == k && $2 != "" { print $2 }' "${BS_VALUES}" >"${pat}"
    [[ -s "${pat}" ]] || continue
    case "${kind}" in
      email) opts=-nHiF ;;
      name) opts=-nHiwF ;;
      *) opts=-nHF ;;
    esac
    if [[ "${kind}" == email || "${kind}" == name ]]; then
      grep "${opts}" -f "${pat}" -- "$@" 2>/dev/null | grep -vE '^[^:]+:[0-9]+:(\$ |PASS \[|FAIL \[)'
    else
      grep "${opts}" -f "${pat}" -- "$@" 2>/dev/null
    fi | cut -d: -f1,2 | sed "s/\$/ ${kind}/"
  done | sort -u
  rm -f "${pat}"
}

# ---------------------------------------------------------------------------------------------------
# The setup link and the welcome email (covered by --self-test)

setup_link_re() { printf 'https://%s%s[?#]token=[A-Za-z0-9_%%~-]+' "$(re_escape "$1")" "$(re_escape "$2")"; }

# link_from_text <host> <setup path> < text: the one setup link for that host, or nothing (none, or two that differ).
link_from_text() {
  local links
  links="$(grep -oE -- "$(setup_link_re "$1" "$2")" | sort -u)"
  [[ -n "${links}" && "$(grep -c . <<<"${links}")" -eq 1 ]] && printf '%s\n' "${links}"
}

link_hosts() { grep -oE 'https://[^/[:space:]"<>]+[^[:space:]"<>]*token=' | sed -E 's#^https://([^/]+)/.*#\1#' | sort -u; }

link_form() { case "$1" in *\?token=*) echo query ;; *\#token=*) echo fragment ;; *) echo none ;; esac; }

token_from_link() {
  local t="${1#*token=}"
  t="${t%%&*}"
  if [[ "${t}" == *%* ]]; then python3 -I -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.argv[1]))' "${t}"; else printf '%s\n' "${t}"; fi
}

token_ok() { [[ "$1" =~ ^[A-Za-z0-9_-]{43}$ ]]; }   # 32 random bytes as base64url without padding (bootstrap 22)

# Mailpit per recipient: we ask Mailpit's search (GET /api/v1/search?query=to:"<addr>") rather than filter the
# message list ourselves, because a message's To can be null in list and search results. JQ_SEARCH_COUNT is the
# search's messages_count (an error unless it is a number); JQ_SEARCH_IDS the IDs it returned. to: is a substring
# match, so our addresses (<tenant>-admin-<run>@example.com) must not end one another; tenant names have no common suffix.
JQ_SEARCH_COUNT='if (.messages_count|type)=="number" then .messages_count else error("no messages_count") end'
JQ_SEARCH_IDS='[.messages[]?.ID|select(.!=null)]'
mail_search_path() { printf '/api/v1/search?limit=1000&query=%s' "$(jq -rn --arg a "$1" '"to:\"\($a)\""|@uri')"; }

# welcome_check <message JSON file> <tenant> <tenant URL>: the bootstrap 23, 28 and 30 rules on one message from
# /api/v1/message/<id>. Sets WELCOME_FAULTS (empty when it passes) and WELCOME_LINK.
WELCOME_FAULTS="" WELCOME_LINK=""
welcome_check() {
  local m="$1" t="$2" url="$3" host txt="${TMP}/wc-text.$$" html="${TMP}/wc-html.$$" tok hl
  host="${url#https://}"; host="${host%%/*}"
  WELCOME_FAULTS="" WELCOME_LINK=""
  jq -r '.Text // ""' "${m}" >"${txt}" 2>/dev/null
  jq -r '.HTML // ""' "${m}" >"${html}" 2>/dev/null
  jq -e --arg a "$(bs_admin_email "${t}")" '(.To|length)==1 and ((.To[0].Address // "")|ascii_downcase)==($a|ascii_downcase)' "${m}" >/dev/null 2>&1 ||
    WELCOME_FAULTS+="recipient "
  jq -e --arg s "Welcome to ${PRODUCT_NAME}" '.Subject==$s' "${m}" >/dev/null 2>&1 || WELCOME_FAULTS+="subject "
  grep -qwF -- "${BS_FIRST[${t}]}" "${txt}" || WELCOME_FAULTS+="first-name "
  grep -qE -- "$(re_escape "${url}")/?([^A-Za-z0-9/?#_-]|\$)" "${txt}" || WELCOME_FAULTS+="tenant-url "   # the URL itself, not only inside the link
  WELCOME_LINK="$(link_from_text "${host}" "${SETUP_PATH}" <"${txt}")"
  if [[ -z "${WELCOME_LINK}" ]]; then
    WELCOME_FAULTS+="link "
  else
    [[ "$(link_form "${WELCOME_LINK}")" == "${LINK_FORM}" ]] || WELCOME_FAULTS+="link-form "
    tok="$(token_from_link "${WELCOME_LINK}")"
    token_ok "${tok}" || WELCOME_FAULTS+="token-shape "
  fi
  [[ "$(link_hosts <"${txt}")" == "${host}" ]] || WELCOME_FAULTS+="link-host "
  grep -qiE 'expire' "${txt}" && grep -qE '[0-9]{4}-[0-9]{2}-[0-9]{2}' "${txt}" || WELCOME_FAULTS+="expiry "
  # A password assignment with a value, once the setup links are out ("Set your password: <link>" is fine).
  sed -E "s#$(setup_link_re "${host}" "${SETUP_PATH}")##g" "${txt}" "${html}" | grep -qiE 'password[[:space:]]*[:=][[:space:]]*[^[:space:]]' &&
    WELCOME_FAULTS+="password "
  if [[ -s "${html}" && -n "${WELCOME_LINK}" ]]; then
    hl="$(sed 's/&amp;/\&/g' "${html}" | grep -oE -- "$(setup_link_re "${host}" "${SETUP_PATH}")" | sort -u)"
    [[ -z "${hl}" || "${hl}" == "${WELCOME_LINK}" ]] || WELCOME_FAULTS+="html-link "
  fi
  rm -f "${txt}" "${html}"
  WELCOME_FAULTS="${WELCOME_FAULTS% }"
  [[ -z "${WELCOME_FAULTS}" ]]
}

csp_ok() { [[ "$1" == "${CSP_WANT}" ]]; }   # exactly that policy: no directive added, none dropped

# setup_headers_ok <headers file> <token file>: bootstrap 27's response headers on GET <setupPath>. Sets HDR_FAULTS.
HDR_FAULTS=""
setup_headers_ok() {
  local h tok
  h="$(tr -d '\r' <"$1")"
  tok="$(cat "$2")"
  HDR_FAULTS=""
  hv() { awk -v n="$1" 'index(tolower($0), n ":") == 1 { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }' <<<"${h}"; }
  head -1 <<<"${h}" | grep -qE '^HTTP/[0-9.]+ 200( |$)' || HDR_FAULTS+="status "
  [[ ",$(hv cache-control | tr -d ' ')," == *,no-store,* ]] || HDR_FAULTS+="cache-control "
  [[ "$(hv referrer-policy)" == no-referrer ]] || HDR_FAULTS+="referrer-policy "
  csp_ok "$(hv content-security-policy)" || HDR_FAULTS+="content-security-policy "
  [[ "$(hv x-content-type-options)" == nosniff ]] || HDR_FAULTS+="x-content-type-options "
  [[ -n "${tok}" ]] && grep -qF -- "${tok}" <<<"${h}" && HDR_FAULTS+="token-in-headers "
  HDR_FAULTS="${HDR_FAULTS% }"
  [[ -z "${HDR_FAULTS}" ]]
}

# FORM_PY <body file> <token file> <query|fragment>: the setup page has a form with a password input; in query mode
# the token sits in exactly one hidden input named token, in fragment mode the page doesn't hold it.
FORM_PY='import html.parser, sys
body, tok, mode = open(sys.argv[1]).read(), open(sys.argv[2]).read(), sys.argv[3]
class P(html.parser.HTMLParser):
    def __init__(self):
        super().__init__()
        self.forms = self.hidden = self.pw = 0
    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        kind = (a.get("type") or "").lower()
        if tag == "form":
            self.forms += 1
        if tag == "input" and kind == "hidden" and a.get("name") == "token" and a.get("value") == tok:
            self.hidden += 1
        if tag == "input" and kind == "password":
            self.pw += 1
p = P()
p.feed(body)
print("forms=%d hidden_token_inputs=%d password_inputs=%d" % (p.forms, p.hidden, p.pw))
want_hidden = 1 if mode == "query" else 0
ok = p.forms >= 1 and p.pw >= 1 and p.hidden == want_hidden and (mode == "query" or tok not in body)
sys.exit(0 if ok else 1)'
form_ok() { python3 -I -c "${FORM_PY}" "$1" "$2" "${3:-${LINK_FORM}}"; }

# ---------------------------------------------------------------------------------------------------
# Status timeline from a Tenant watch (covered by --self-test)

# One line per Tenant version: "<name> rv= gen= og= phase= tr= ap=<status>/<reason> prov= inv= act= resend=".
JQ_TL='select(type=="object" and has("object"))|.object as $o|($o.status // {}) as $s|
  ([$s.conditions[]?|select(.type=="TenantReady")][0] // {}) as $tr|([$s.conditions[]?|select(.type=="AdminProvisioned")][0] // {}) as $ap|
  "\($o.metadata.name) rv=\($o.metadata.resourceVersion) gen=\($o.metadata.generation) og=\($s.observedGeneration // "-") phase=\($s.phase // "-") tr=\($tr.status // "-") ap=\($ap.status // "-")/\($ap.reason // "-") prov=\($s.adminProvisioned // false) inv=\($s.invitationSent // false) act=\($s.adminActivated // false) resend=\($s.inviteResendHandled // "-")"'
timeline() { jq -r "${JQ_TL}" "$1" 2>/dev/null | awk '!seen[$1 " " $2]++'; }

TL_AWK='function v(k,   i) { for (i = 2; i <= NF; i++) if (index($i, k "=") == 1) return substr($i, length(k) + 2); return "" }'

# bootstrap 12: before the first version with prov=true, no version has AdminProvisioned True, and every version with
# prov=true has TenantReady True; and WaitingForTenantReady shows before the first TenantReady True.
tl_waits_for_ready() {
  awk -v t="$1" "${TL_AWK}"'
    $1 != t { next }
    { n++ }
    !ready && v("tr") == "True" { ready = 1 }
    !ready && v("ap") == "False/WaitingForTenantReady" { waited = 1 }
    v("prov") == "true" && !seen_prov { seen_prov = 1; if (v("tr") != "True") bad = 1 }
    !seen_prov && v("ap") ~ /^True\// { bad = 1 }
    END { exit (n == 0 || bad || !waited) }' "$2"
}

# bootstrap 15: the first version with prov=true has AdminProvisioned True with reason InvitationPending.
tl_first_prov_pending() {
  awk -v t="$1" "${TL_AWK}"'$1 == t && v("prov") == "true" { found = 1; r = (v("ap") == "True/InvitationPending") ? 0 : 1; exit } END { exit (found ? r : 1) }' "$2"
}

# bootstrap 15, 19: from the first TenantReady True until the first inv=true (or the end), every version is Ready with
# TenantReady True and observedGeneration equal to generation.
tl_steady() {
  awk -v t="$1" "${TL_AWK}"'
    $1 != t || done { next }
    v("tr") == "True" { on = 1 }
    on { m++; if (v("phase") != "Ready" || v("tr") != "True" || v("og") != v("gen")) bad = 1; if (v("inv") == "true") done = 1 }
    END { exit (m == 0 || bad) }' "$2"
}

tl_act_monotonic() { # bootstrap 26: once act=true, never false again
  awk -v t="$1" "${TL_AWK}"'$1 == t && v("act") == "true" { on = 1 } $1 == t && on && v("act") != "true" { bad = 1 } END { exit bad }' "$2"
}

# bootstrap 34: the first version with resend=<value> has inv=false, and the version before it had inv=true: the reissue
# is recorded in one status write.
tl_resend_one_write() {
  awk -v t="$1" -v r="$2" "${TL_AWK}"'
    $1 != t { next }
    v("resend") == r { found = 1; ok = (v("inv") == "false" && prev == "true"); exit }
    { prev = v("inv") }
    END { exit !(found && ok) }' "$3"
}

tl_reasons() { awk -v t="$1" "${TL_AWK}"'$1 == t && v("ap") != last { printf "%s%s", (n++ ? " -> " : ""), v("ap"); last = v("ap") } END { print "" }' "$2"; }

# ---------------------------------------------------------------------------------------------------
# Rules on objects (covered by --self-test)

# bootstrap 15: a settled Tenant whose admin is still pending.
JQ_SETTLED_PENDING='.status.adminProvisioned==true and .status.invitationSent==true and (.status.adminActivated // false)==false and
  ([.status.conditions[]?|select(.type=="AdminProvisioned" and .status=="True" and .reason=="InvitationSent")]|length==1) and
  .status.phase=="Ready" and ([.status.conditions[]?|select(.type=="TenantReady" and .status=="True")]|length==1) and
  .status.observedGeneration==.metadata.generation'

# bootstrap 6, 9 (args t, uid, bp, key): the generated Secret's type, keys, labels and single controller owner.
# bootstrap 10 (args s, k): the env entries named k across the containers are exactly one, taken from secretKeyRef s/k,
# with no literal value and not optional.
JQ_GEN_ENV='length==1 and (.[0]|has("value")|not) and (.[0].valueFrom.secretKeyRef|.name==$s and .key==$k and (.optional // false)==false)'
JQ_GEN_SECRET_META='.type=="Opaque" and ((.data // {})|keys)==[$key] and
  .metadata.labels["app.kubernetes.io/managed-by"]=="tlm-tenant-operator" and .metadata.labels["tlm.quantaspace.com/tenant"]==$t and
  .metadata.labels["tlm.quantaspace.com/generated-for"]==$bp and ((.metadata.ownerReferences // [])|length==1) and
  ([.metadata.ownerReferences[]|select(.apiVersion=="tlm.quantaspace.com/v1alpha1" and .kind=="Tenant" and .name==$t and .uid==$uid and .controller==true)]|length==1)'

# bootstrap 41 (args label, svcs JSON, mailns, port): allow-egress-platform-mail as the operator writes it, and nothing more.
JQ_EGRESS_NP='(.spec.podSelector.matchLabels // {}|length==0) and (.spec.podSelector.matchExpressions|length==1) and
  (.spec.podSelector.matchExpressions[0]|.key==$label and .operator=="In" and ((.values|sort)==($svcs|sort))) and
  .spec.policyTypes==["Egress"] and ((.spec.ingress // [])|length==0) and (.spec.egress|length==1) and
  .spec.egress[0].to==[{namespaceSelector:{matchLabels:{"kubernetes.io/metadata.name":$mailns}},podSelector:{matchLabels:{"app.kubernetes.io/name":"mailpit"}}}] and
  .spec.egress[0].ports==[{protocol:"TCP",port:($port|tonumber)}]'

# bootstrap 45 (args label, svcs JSON, ports JSON): allow-from-tenant-operator as the operator writes it.
JQ_OPACCESS_NP='(.spec.podSelector.matchLabels // {}|length==0) and (.spec.podSelector.matchExpressions|length==1) and
  (.spec.podSelector.matchExpressions[0]|.key==$label and .operator=="In" and ((.values|sort)==($svcs|sort))) and
  .spec.policyTypes==["Ingress"] and ((.spec.egress // [])|length==0) and (.spec.ingress|length==1) and
  .spec.ingress[0].from==[{namespaceSelector:{matchLabels:{"kubernetes.io/metadata.name":"tlm-system"}},podSelector:{matchLabels:{"app.kubernetes.io/name":"tlm-tenant-operator"}}}] and
  ((.spec.ingress[0].ports|map({protocol:(.protocol // "TCP"),port})|sort_by(.port))==($ports|unique|map({protocol:"TCP",port:.})))'

JQ_ROLEBINDING='.roleRef=={apiGroup:"rbac.authorization.k8s.io",kind:"ClusterRole",name:$role} and
  .subjects==[{kind:"ServiceAccount",name:"tlm-tenant-operator",namespace:"tlm-system"}]'

JQ_SECRETS_ROLE='[.rules[]|{g:(.apiGroups // []|sort),r:(.resources // []|sort),v:(.verbs|sort),n:(.resourceNames // [])}]==
  [{g:[""],r:["secrets"],v:["create","delete","get","patch"],n:[]}]'


# The hooks, generated Secrets and mail senders declared by the catalog's blueprints (test blueprints excluded).
JQ_HOOKS='[.items[]|select(.metadata.name|startswith("e2e-")|not)|{bp:.metadata.name, o:(.spec.onboarding // {}),
    gs:(.spec.generatedSecrets // []), pe:(.spec.platformEgress // [])}] as $b |
  {provision:[$b[]|select(.o.provisionAdmin)|{bp, path:.o.provisionAdmin.path, port:.o.provisionAdmin.servicePort, setupPath:.o.provisionAdmin.setupPath}],
   invite:[$b[]|select(.o.inviteAdmin)|{bp, path:.o.inviteAdmin.path, port:.o.inviteAdmin.servicePort}],
   status:[$b[]|select(.o.adminStatus)|{bp, path:.o.adminStatus.path, port:.o.adminStatus.servicePort}],
   secrets:[$b[]|.bp as $n|.gs[]|{bp:$n, name, key}],
   mail:[$b[]|select(.pe|index("mail"))|.bp]|sort}'

# args_with_flag <args JSON array> <flag> <value>: the args with every <flag>=... replaced by one <flag>=<value>.
args_with_flag() { jq -c --arg f "$2" --arg v "$3" '[.[]|select(startswith($f + "=")|not)] + [$f + "=" + $v]' <<<"$1"; }

pf_port() { sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+) -> [0-9]+$/\1/p' "$1" 2>/dev/null | head -1; }

# users_row_ok <pg_users line> <state> <hash null: true|false> <used: true|false|-> <check ttl: yes|no>.
# The line is "count role state password_hash_is_null ttl_seconds token_used total_users".
users_row_ok() {
  local c role st hn ttl used total
  read -r c role st hn ttl used total <<<"$1"
  [[ "${c}" == 1 && "${total}" == 1 && "${role}" == workspace-admin && "${st}" == "$2" && "${hn}" == "$3" ]] || return 1
  [[ "$4" == - || "${used}" == "$4" ]] || return 1
  [[ "$5" != yes ]] || { [[ "${ttl}" =~ ^[0-9]+$ ]] && ((ttl >= SETUP_TTL - SETUP_TTL_SLACK && ttl <= SETUP_TTL + SETUP_TTL_SLACK)); }
}

# A probe pod that passes restricted Pod Security, with the TLM service label only when given. It never carries
# app.kubernetes.io/name, so no Service selects it.
# The optional 6th argument, "operator", makes the positive control for allow-from-tenant-operator. Its labels are
# exactly app.kubernetes.io/name=tlm-tenant-operator and our probe marker (which cleanup deletes by), never
# pod-template-hash or any other ReplicaSet selector label, so the operator's ReplicaSet can't adopt it. It has
# a readiness gate nothing ever sets: the pod never turns Ready, so it never joins the
# operator's webhook or metrics Service, while NetworkPolicy, which ignores readiness, still selects it.
debug_pod_json() { # <namespace> <name> <image> <service label value|-> <serviceaccount|-> [operator]
  jq -cn --arg ns "$1" --arg n "$2" --arg img "$3" --arg svc "$4" --arg sa "$5" --arg sl "${SVC_LABEL}" --arg el "${E2E_LABEL}" --arg pl "${PROBE_LABEL}" \
    --arg op "${6:-}" --arg ol "${OP_POD_LABEL_KEY}" --arg ov "${OP_POD_LABEL_VALUE}" --arg gate "${PROBE_GATE}" '
    {apiVersion:"v1",kind:"Pod",metadata:{name:$n,namespace:$ns,labels:(if $op=="operator" then {($pl):"true",($ol):$ov}
       else {($el):"true",($pl):"true"} + (if $svc=="-" then {} else {($sl):$svc} end) end)},
     spec:({automountServiceAccountToken:false,restartPolicy:"Never",terminationGracePeriodSeconds:0,activeDeadlineSeconds:900,
       securityContext:{runAsNonRoot:true,runAsUser:65532,runAsGroup:65532,seccompProfile:{type:"RuntimeDefault"}},
       containers:[{name:"probe",image:$img,imagePullPolicy:"IfNotPresent",command:["python3","-c","import time; time.sleep(900)"],
         resources:{requests:{cpu:"10m",memory:"32Mi"},limits:{cpu:"100m",memory:"64Mi"}},
         securityContext:{allowPrivilegeEscalation:false,readOnlyRootFilesystem:true,capabilities:{drop:["ALL"]}}}]}
       + (if $sa=="-" then {} else {serviceAccountName:$sa} end)
       + (if $op=="operator" then {readinessGates:[{conditionType:$gate}]} else {} end))}'
}

# SMTP_PY host port [connect timeout s]: connects, reads the banner, sends EHLO and QUIT. Prints only reply codes,
# never the banner text. The connect limit defaults to PROBE_CONNECT_S; replies get 8s.
SMTP_PY='import socket, sys
host, port = sys.argv[1], int(sys.argv[2])
limit = float(sys.argv[3]) if len(sys.argv) > 3 else 20
try:
    s = socket.create_connection((host, port), timeout=limit)
except socket.timeout:
    print("TCP_TIMEOUT"); sys.exit(0)
except OSError as e:
    print("TCP_ERROR", type(e).__name__); sys.exit(0)
s.settimeout(8)
f = s.makefile("rb")
try:
    banner = f.readline().decode(errors="replace").strip()
    s.sendall(b"EHLO e2e-probe.example.com\r\n")
    lines = []
    while True:
        line = f.readline().decode(errors="replace").rstrip()
        if not line:
            break
        lines.append(line)
        if line[3:4] == " ":
            break
    s.sendall(b"QUIT\r\n")
except OSError as e:
    print("SMTP_FAILED", type(e).__name__); sys.exit(0)
ok = banner.startswith("220") and lines and lines[-1].startswith("250")
print("SMTP_EHLO_OK" if ok else "SMTP_BAD", banner[:3] or "-", lines[-1][:3] if lines else "-")'

# Tempo traces as one object per span: {name, service, rtenant (the resource's tenant), attrs}. Reads Tempo's v1
# (batches) and v2 (resourceSpans) shapes, as gateway_parent_link does.
JQ_SPANS='def kv: [.[]?|{key, value: (.value|(.stringValue // .intValue // .boolValue // .doubleValue // "?")|tostring)}]|from_entries;
  (.batches // .trace.batches // .resourceSpans // .trace.resourceSpans // [])[]
  | (.resource.attributes|kv) as $r
  | (.scopeSpans // .instrumentationLibrarySpans // [])[].spans[]
  | {name, service: ($r["service.name"] // ""), rtenant: ($r.tenant // ""), attrs: (.attributes|kv)}'

# bootstrap 47 (arg g): "service | span" for every gateway span that still has a url.query attribute, or a query in its URL
# attributes. The OTel Collector strips the query; nothing should be left.
JQ_GW_QUERY="${JQ_SPANS}"' | select(.service|startswith($g)) | select((.attrs|has("url.query")) or
    ([.attrs["http.url"], .attrs["url.full"], .attrs["http.target"]]|map(select(. != null))|any(contains("?"))))
  | "\(.service) | \(.name)"'

# bootstrap 56: the message of the Tenant CRD's spec.admin transition rule (a rule using oldSelf that mentions admin), or nothing.
JQ_ADMIN_CEL_MSG='[..|objects|select(has("x-kubernetes-validations"))|."x-kubernetes-validations"[]?
  |select(((.rule // "")|contains("oldSelf")) and (((.rule // "") + " " + (.message // ""))|test("admin")))|.message // empty]|first // empty'

# CLIENT_PY host port path cert key [connect s]: POST {} over mTLS with the given client cert (server not verified;
# we test the client identity). Prints only "HTTP <code> <error field>" or a connect outcome.
CLIENT_PY='import json, socket, ssl, sys
host, port, path, cert, key = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
limit = float(sys.argv[6]) if len(sys.argv) > 6 else 20
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
try:
    ctx.load_cert_chain(cert, key)
except OSError as e:
    print("CERT_ERROR", type(e).__name__); sys.exit(0)
try:
    s = socket.create_connection((host, port), timeout=limit)
except socket.timeout:
    print("TCP_TIMEOUT"); sys.exit(0)
except OSError as e:
    print("TCP_ERROR", type(e).__name__); sys.exit(0)
try:
    t = ctx.wrap_socket(s, server_hostname=host)
    t.sendall(("POST " + path + " HTTP/1.1\r\nHost: " + host + "\r\nContent-Type: application/json\r\n"
               "Idempotency-Key: e2e-forbidden-client\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}").encode())
    data = b""
    while True:
        chunk = t.recv(4096)
        if not chunk:
            break
        data += chunk
except (ssl.SSLError, OSError) as e:
    print("TLS_FAILED", type(e).__name__); sys.exit(0)
head, _, body = data.partition(b"\r\n\r\n")
code = head.split(b" ")[1].decode() if head.startswith(b"HTTP/") else "-"
try:
    err = json.loads(body.decode()).get("error", "-")
except ValueError:
    err = "-"
print("HTTP", code, err)'
forbidden_ok() { [[ "$1" == "HTTP 403 forbidden_client" ]]; }

# ens_reserved_doc <tenant name>: an ExtendedNamespace with one ordinary service (the positive control) and the
# reserved names as services.
ens_reserved_doc() {
  jq -cn --arg t "$1" --arg l "${E2E_LABEL}" --arg m "${BS_LABEL}" --arg ctl "${CLIENT_CERT_BP}" --args '{apiVersion:"tlm.quantaspace.com/v1alpha1",
    kind:"ExtendedNamespace",metadata:{name:$t,labels:{($l):"true",($m):"true"}},spec:{tenantName:$t,plan:"free",services:([$ctl]+$ARGS.positional)}}' \
    "${RESERVED_NAMES[@]}"
}

# span_with_tenant <span name> <tenant> < trace: one compact span object of that name carrying the tenant as a span
# or resource attribute, or nothing.
span_with_tenant() { jq -c --arg n "$1" --arg t "$2" "[${JQ_SPANS}|select(.name==\$n and (.attrs.tenant==\$t or .rtenant==\$t))][0] // empty"; }

# token_spans <token> < trace: "service | span | attribute key" for every span attribute holding the token.
token_spans() { jq -r --arg tok "$1" "${JQ_SPANS}"' | . as $s | .attrs|to_entries[]|select(.value|contains($tok))|"\($s.service) | \($s.name) | \(.key)"'; }

# dashboards_ok <nexus services JSON> <tlm onboarding JSON>: the dashboard rows bootstrap 49 names.
dashboards_ok() {
  jq -e '[.. | .expr? // empty] as $e | ([$e[]|select(test("/users\\|/users/status\\|/setup\\|/welcome"))]|length>=2) and
    ([$e[]|select(contains("nexus_notification_emails_total"))]|length>=1) and ([$e[]|select(contains("route=\"/setup\""))]|length>=1)' "$1" >/dev/null 2>&1 &&
    jq -e '[.. | .expr? // empty] as $e | ([$e[]|select(contains("tlm_onboarding_steps_total"))]|length>=2) and
      ([$e[]|select(contains("tlm_onboarding_step_duration_seconds_bucket"))]|length>=1) and (.uid=="tlm-onboarding")' "$2" >/dev/null 2>&1
}

# evidence_files: the evidence files the summary scans, in the evidence directory, without the summary itself.
# Only the files this script writes (40 to 89). Files 9x come from other tools, which scan them themselves. So do
# the files other tools may write into the same range when they share the directory (EXTERNAL_EVIDENCE): the
# walkthrough recorder's cast and GIF checks, which show the walkthrough admin at example.com on purpose and have
# their own scan, and the Nexus services' own unit, contract, vector, lockfile and catalog runs (search 43 skips
# them too, app_e2e_evidence).
EXTERNAL_EVIDENCE='^(5[23]-(cast-hygiene|gif-meta)|70-nexus-|71-store-contract|72-contract-test|73-jwt-vectors|77-deps|78-default-catalog)'
evidence_files() { ls [4-8][0-9]-*.txt 53-operator.log 65-httproute.* 2>/dev/null | grep -v '^69-' | grep -vE "${EXTERNAL_EVIDENCE}"; }

# ---------------------------------------------------------------------------------------------------
# Cluster helpers

bs_tenant_doc() { # <name> <plan> <features JSON>
  jq -cn --arg n "$1" --arg p "$2" --argjson f "$3" --argjson a "$(bs_admin_json "$1")" --arg l "${E2E_LABEL}" --arg m "${BS_LABEL}" \
    '{apiVersion:"tlm.quantaspace.com/v1alpha1",kind:"Tenant",metadata:{name:$n,labels:{($l):"true",($m):"true"}},
      spec:{displayName:$n,subdomain:$n,plan:$p,admin:$a,features:$f}}'
}

bs_create() { # <label> <name> <plan> <features JSON>
  BS_DOC[$2]="$(bs_tenant_doc "$2" "$3" "$4")"
  doc "$2.json" "${BS_DOC[$2]}"
  expect_allowed "$1" "create Tenant $2 (plan $3)" "k apply --server-side --field-manager=tlm-e2e -f \$M/$2.json"
}

tenant_is() { tenant_json "$1" 2>/dev/null | jq -e "$2" >/dev/null 2>&1; }
# activation_limit <seconds since the invitation>: how long activation may take to reach the Tenant. The operator polls
# every age/10, at most every 10 minutes, so a setup right after a poll waits one interval. 15s are for the poll itself.
activation_limit() {
  local s=$(($1 / 10))
  ((s <= 600)) || s=600
  ((s += 15))
  echo $((s > ACTIVATION_SECONDS ? s : ACTIVATION_SECONDS))
}
reason_is() { [[ "$(cond "$1" AdminProvisioned reason 2>/dev/null)" == "$2" ]]; }
tenant_rv() { k get tenant "$1" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null; }
tenant_url() { tenant_json "$1" | jq -r '.status.url // ""'; }

bs_status() { # the onboarding part of a Tenant's status, and TenantReady and AdminProvisioned
  printf '$ %s\n' "k get tenant $1 -o json | jq <phase, flags, TenantReady and AdminProvisioned>" >>"${EV}"
  tenant_json "$1" | jq -r '"\(.metadata.name): phase=\(.status.phase // "-") generation=\(.metadata.generation) observedGeneration=\(.status.observedGeneration // "-") adminProvisioned=\(.status.adminProvisioned|tostring) invitationSent=\(.status.invitationSent|tostring) adminActivated=\(.status.adminActivated|tostring) inviteResendHandled=\(.status.inviteResendHandled // "-")",
    (.status.conditions[]?|select(.type=="TenantReady" or .type=="AdminProvisioned")|"  \(.type) | \(.status) | \(.reason) | \(.message) | ltt \(.lastTransitionTime)")' |
    bs_redact | tee -a "${EV}"
}

bs_delete_tenants() {
  local names n
  names="$(k get tenants -l "${BS_LABEL}=true" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)"
  [[ -n "${names}" ]] || return 0
  cmd "k delete tenants -l ${BS_LABEL}=true --wait=false"
  for n in ${names}; do
    wait_until 300 "namespace tenant-${n} gone" bash -c "! kubectl --context ${CONTEXT} get namespace tenant-${n} >/dev/null 2>&1" \
    && wait_until 60 "Tenant ${n} gone" tenant_absent "${n}"
  done
}

# Mailpit's API through a port-forward to its Service, on a free local port. mailpit_api starts it when it isn't
# running and restarts it once when a request fails (the pod behind it may have been replaced).
mailpit_pf_start() {
  local i
  mailpit_pf_stop
  : >"${TMP}/mp-pf.out"
  bg_kubectl "${TMP}/mp-pf.out" -n "${MAIL_NS}" port-forward "svc/${MAIL_SVC}" ":${MAIL_UI_PORT}"
  MP_PF_PID="${BG_PID}"
  for i in $(seq 50); do
    MP_PORT="$(pf_port "${TMP}/mp-pf.out")"
    [[ -n "${MP_PORT}" ]] && return 0
    kill -0 "${MP_PF_PID}" 2>/dev/null || break
    sleep 0.2
  done
  mailpit_pf_stop
  return 1
}

mailpit_pf_stop() {
  stop_bg "${MP_PF_PID}"
  MP_PF_PID="" MP_PORT=""
}

mailpit_api() { # <path> [curl args]
  if [[ -z "${MP_PF_PID}" ]] || ! kill -0 "${MP_PF_PID}" 2>/dev/null; then mailpit_pf_start || return 1; fi
  curl -sS --max-time 10 "http://127.0.0.1:${MP_PORT}$1" "${@:2}" 2>/dev/null ||
    { mailpit_pf_start && curl -sS --max-time 10 "http://127.0.0.1:${MP_PORT}$1" "${@:2}" 2>/dev/null; }
}

mail_list() { mailpit_api "/api/v1/messages?limit=1000"; }
mail_search() { mailpit_api "$(mail_search_path "$1")"; }
mail_ids() { local l; l="$(mail_search "$1")" || return 1; jq -r "${JQ_SEARCH_IDS}[]" <<<"${l}"; }
mail_count() {
  local l n
  l="$(mail_search "$1")" && n="$(jq -r "${JQ_SEARCH_COUNT}" <<<"${l}" 2>/dev/null)" || { echo error; return 1; }
  echo "${n}"
}
mail_count_is() { [[ "$(mail_count "$(bs_admin_email "$1")")" == "$2" ]]; }
mail_msg() { mailpit_api "/api/v1/message/$1" >"$2" && jq -e '.ID' "$2" >/dev/null 2>&1; }   # <id> <file>

# record_mail_count <label> <tenant> <want> <why>: one recorded, redacted count and its verdict.
record_mail_count() {
  local n
  printf '$ %s\n' "curl -s 'http://127.0.0.1:<port-forward>/api/v1/search?limit=1000&query=to:\"<admin of $2>\"' | jq .messages_count" >>"${EV}"
  n="$(mail_count "$(bs_admin_email "$2")")"
  note "  ${n}"
  [[ "${n}" == "$3" ]]
  check "$1" "Mailpit holds exactly $3 message(s) to the admin of $2 $4" $? "got ${n}"
}

# read_welcome <tenant> <id>: fetches the message, checks it (welcome_check), registers its token, and records
# To, Subject and the body, redacted. Sets BS_TOK[tenant] to the token's private file.
read_welcome() {
  local t="$1" id="$2" f="${TMP}/msg-$1-$2.json" url tok n
  printf '$ %s\n' "curl -s http://127.0.0.1:<port-forward>/api/v1/message/${id}   # To, Subject and Text, redacted" >>"${EV}"
  mail_msg "${id}" "${f}" || { note "  could not read message ${id}"; return 1; }
  url="$(tenant_url "${t}")"
  welcome_check "${f}" "${t}" "${url}"
  local rc=$?
  if [[ -n "${WELCOME_LINK}" ]]; then
    tok="$(token_from_link "${WELCOME_LINK}")"
    bs_remember token "${tok}"
    n=$(( $(ls "${TMP}"/tok-"${t}"-* 2>/dev/null | wc -l) + 1 ))
    BS_TOK[$t]="${TMP}/tok-${t}-${n}"
    printf '%s' "${tok}" >"${BS_TOK[$t]}"
    chmod 600 "${BS_TOK[$t]}"
  fi
  jq -r '"To: \([.To[]?|.Address]|join(", "))", "From: \(.From.Address // "-")", "Subject: \(.Subject)", "Text:", (.Text // "")' "${f}" |
    sed 's/^/    /' | bs_redact | tee -a "${EV}" >/dev/null
  note "  link form: $(link_form "${WELCOME_LINK}"), host: $(link_hosts <<<"$(jq -r '.Text // ""' "${f}")" | tr '\n' ' ')"
  rm -f "${f}"
  return "${rc}"
}

# pg_users <tenant>: the admin's row and the user count in the app's database, never a hash or token column.
PG_USERS_SQL="SELECT count(*), coalesce(min(u.role),'-'), coalesce(min(u.state),'-'), coalesce(bool_and(u.password_hash IS NULL)::text,'-'), coalesce(min(extract(epoch FROM (t.expires_at - t.created_at)))::bigint::text,'-'), coalesce(bool_or(t.used_at IS NOT NULL)::text,'-') FROM users u LEFT JOIN setup_tokens t ON t.user_id = u.id WHERE lower(u.email) = lower(:'email');
SELECT count(*) FROM users;"
pg_primary() { k -n "tenant-$1" get clusters.postgresql.cnpg.io "${PG_CLUSTER}" -o jsonpath='{.status.currentPrimary}' 2>/dev/null; }
pg_users() {
  local pod
  pod="$(pg_primary "$1")"
  [[ -n "${pod}" ]] || { echo "no-primary"; return 1; }
  printf '%s\n' "${PG_USERS_SQL}" | k -n "tenant-$1" exec -i "${pod}" -c postgres -- \
    psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1 -d "${HOOK_PROVISION_BP}" -v email="$(bs_admin_email "$1")" 2>&1 | tr '\n' ' ' | sed 's/ *$//'
}
record_pg_users() { # <tenant>: records the query and the line; prints the line
  local line
  printf '$ %s\n' "printf '%s' \"\$PG_USERS_SQL\" | k -n tenant-$1 exec -i \$(primary) -c postgres -- psql -X -tA -F' ' -d ${HOOK_PROVISION_BP} -v email=<admin of $1>   # count role state hash_is_null ttl_s token_used total" >>"${EV}"
  line="$(pg_users "$1")"
  printf '%s\n' "  ${line}" | bs_redact | tee -a "${EV}" >&2
  printf '%s\n' "${line}"
}

# secret_fp <namespace> <name> <key>: uid, resourceVersion, type, keys, decoded byte length, alphabet and SHA-256.
# The value only flows through pipes; it is never printed.
secret_fp() {
  local j b sha alpha
  j="$(k -n "$1" get secret "$2" -o json 2>/dev/null)" || { echo absent; return 1; }
  b="$(jq -r --arg k "$3" '.data[$k] // ""' <<<"${j}" | base64 -d 2>/dev/null | wc -c | tr -d ' ')"
  sha="$(jq -r --arg k "$3" '.data[$k] // ""' <<<"${j}" | base64 -d 2>/dev/null | sha256sum | cut -d' ' -f1)"
  if jq -r --arg k "$3" '.data[$k] // ""' <<<"${j}" | base64 -d 2>/dev/null | grep -qxE '[A-Za-z0-9_-]+'; then alpha=base64url; else alpha=other; fi
  jq -r --arg b "${b}" --arg s "${sha}" --arg a "${alpha}" \
    '"uid=\(.metadata.uid) rv=\(.metadata.resourceVersion) created=\(.metadata.creationTimestamp) type=\(.type) keys=\(.data // {}|keys|join(",")) bytes=\($b) alphabet=\($a) sha256 \($s)"' <<<"${j}"
}
fp_field() { tr ' ' '\n' <<<"$1" | sed -n "s/^$2=//p"; }   # <fp line> <uid|rv|bytes|...>
fp_sha() { sed -nE 's/.* sha256 ([0-9a-f]{64})$/\1/p' <<<"$1"; }

jwt_remember() { # <tenant>: registers the generated value and its base64 form for the leak greps
  local v
  v="$(k -n "tenant-$1" get secret "${GEN_SECRET}" -o json 2>/dev/null | jq -r --arg k "${GEN_KEY}" '.data[$k] // ""')"
  [[ -n "${v}" ]] || return 1
  bs_remember jwt64 "${v}"
  bs_remember jwt "$(base64 -d <<<"${v}" 2>/dev/null)"
}

prom_val() { promq "$1" 2>/dev/null | jq -r '.data.result[0].value[1] // "0"' 2>/dev/null || echo 0; }
prom_rec() { # <query>: records the query and its value; prints the value
  local v
  printf '$ %s\n' "promq '$1' | jq -r '.data.result[0].value[1] // 0'" >>"${EV}"
  v="$(prom_val "$1")"
  echo "  ${v}" | tee -a "${EV}" >&2
  printf '%s\n' "${v}"
}
http_sel() { # <tenant> <method> <route> [code regex] [metric]: the series selector, one series per pod and code
  printf '%s{tenant="%s",method="%s",route="%s"%s}' "${5:-http_requests_total}" "$1" "$2" "$3" "${4:+,code=~\"$4\"}"
}
http_count() { printf 'sum(%s)' "$(http_sel "$@")"; }
hook_series_for() { # <method> <route> <tenant ...>: each tenant has a series of that route in its own namespace
  local res t
  res="$(promq "count by (namespace, tenant) (http_requests_total{method=\"$1\",route=\"$2\"})" | jq -r '.data.result[]|"\(.metric.namespace) \(.metric.tenant)"')"
  for t in "${@:3}"; do grep -qx "tenant-${t} ${t}" <<<"${res}" || return 1; done
}
invite_502_seen() { # <tenant>: its POST <invite path> 502 counter rose in the run, as Prometheus has it now
  counter_rose 0 "$(EV=/dev/null prom_increase "${BS_T0}" "$(http_sel "$1" POST "${HOOK_INVITE_PATH}" 502)" 2>/dev/null)" 1
}   # same arguments: the instant total over the pods up now

# prom_increase <since epoch> <series selector>: how much the counters the selector matches grew after <since>,
# summed over every series, so over every pod, including pods deleted since. We read the raw samples, never
# Prometheus' increase(), which extrapolates and drops the first sample of a new series:
#   - a series with a sample at or before <since> counts from its last such sample (the baseline);
#   - a series first seen after <since> (a new pod, or a new code) counts from 0, so its first value counts;
#   - a drop between two samples is a reset (the process restarted), so the value after it counts in full.
# A pod's calls after its last scrape and before it died are invisible to any metric; the row and Mailpit
# checks beside each use of this cover that gap. Prints a number, or "error" when the query fails.
PROM_LOOKBACK=180   # seconds before <since> to look for the baseline sample: several scrape intervals
prom_increase() {
  local w v
  w=$(($(date -u +%s) - $1 + PROM_LOOKBACK))
  printf '$ %s\n' "promq '$2[${w}s]' | jq --argjson since $1 \"\${JQ_INCREASE}\"   # raw samples; resets and new pods counted" >>"${EV}"
  v="$(promq "$2[${w}s]" 2>/dev/null | jq -r --argjson since "$1" "${JQ_INCREASE}" 2>/dev/null)"
  [[ "${v}" =~ ^[0-9.e+]+$ ]] || v=error
  echo "  ${v}" | tee -a "${EV}" >&2
  printf '%s\n' "${v}"
}
JQ_INCREASE='if .status != "success" or .data.resultType != "matrix" then error("query failed") else . end
  | [.data.result[]
     | ([.values[] | map(tonumber)] | sort_by(.[0])) as $s
     | ([$s[] | select(.[0] <= $since)] | last) as $b
     | (if $b == null then [[$since, 0]] + $s else [$b] + [$s[] | select(.[0] > $since)] end) as $p
     | [range(1; $p|length) as $i | if $p[$i][1] >= $p[$i-1][1] then $p[$i][1] - $p[$i-1][1] else $p[$i][1] end] | add // 0]
  | add // 0' 
scrape_now() { # waits for a scrape of each namespace (and the operator) newer than now
  local t0 ns
  t0="$(date -u +%s)"
  for ns in "$@"; do
    if [[ "${ns}" == operator ]]; then wait_until 120 "a scrape of the tenant operator" op_scraped_after "${t0}"
    else wait_until 120 "a scrape of ${ns}" scraped_after "${ns}" "${t0}"; fi
  done
}

# The status watch: every version of every bootstrap Tenant, raw, into TL_RAW (private: it holds spec.admin).
start_status_watch() {
  touch "${TMP}/bs_watch.on"
  (
    while [[ -e "${TMP}/bs_watch.on" ]]; do
      kubectl --context "${CONTEXT}" get tenants -l "${BS_LABEL}=true" -w --output-watch-events -o json >>"${TL_RAW}" 2>>"${TMP}/bs_watch.err"
      sleep 1
    done
  ) &
  BS_WATCH_PID=$!
}

stop_status_watch() {
  rm -f "${TMP}/bs_watch.on"
  [[ -n "${BS_WATCH_PID}" ]] || return 0
  pkill -P "${BS_WATCH_PID}" 2>/dev/null
  kill "${BS_WATCH_PID}" 2>/dev/null
  wait "${BS_WATCH_PID}" 2>/dev/null
  BS_WATCH_PID=""
}

# restart_operator: deletes the leading tenant operator pod (its log saved first) and waits for another to lead.
restart_operator() {
  local old new
  old="$(operator_pod)"
  [[ -n "${old}" ]] || { note "  no tenant operator pod leads, so there is none to restart"; return 1; }
  save_operator_log
  cmd "k -n ${OP_NS} delete pod ${old} --wait=true"
  wait_until 180 "another operator pod to lead" operator_pod_changed "${old}"
  wait_until 180 "the tenant operator Available" operator_available
  new="$(operator_pod)"
  note "  operator pod ${old} -> ${new}"
  [[ -n "${new}" && "${new}" != "${old}" ]]
}

# touch_tenant <tenant> <label|annotation> <n>: one forced reconcile; prints the resourceVersion of our own write.
touch_tenant() {
  local how=label key="${TOUCH_LABEL}"
  [[ "$2" == annotation ]] && how=annotate key="${POKE_ANNOTATION}"
  local field=labels
  [[ "${how}" == annotate ]] && field=annotations
  # kubectl label/annotate -o prints the object from before the patch, so we patch and print the result.
  printf '$ %s\n' "k patch tenant $1 --type=merge -p '{\"metadata\":{\"${field}\":{\"${key}\":\"$3\"}}}' -o jsonpath='{.metadata.resourceVersion}'" >>"${EV}"
  k patch tenant "$1" --type=merge -p "$(jq -cn --arg f "${field}" --arg k "${key}" --arg v "$3" '{metadata:{($f):{($k):$v}}}')" \
    -o jsonpath='{.metadata.resourceVersion}' 2>&1 | tee -a "${EV}"
  echo >>"${EV}"
}

# The operator's --gateway-address, replaced for bootstrap 13 and put back by gateway_restore (and the EXIT trap).
manager_index() { k -n "${OP_NS}" get deploy "${OP_DEPLOY}" -o json | jq -r '[.spec.template.spec.containers[].name]|index("manager")'; }
gateway_patch() { # <address>
  local i args
  i="$(manager_index)"
  [[ "${i}" =~ ^[0-9]+$ ]] || return 1
  if [[ "${GATEWAY_PATCHED}" -eq 0 ]]; then
    k -n "${OP_NS}" get deploy "${OP_DEPLOY}" -o json | jq -c ".spec.template.spec.containers[${i}].args" >"${OP_ARGS_BACKUP}"
    jq -e 'type=="array"' "${OP_ARGS_BACKUP}" >/dev/null || return 1
  fi
  args="$(args_with_flag "$(cat "${OP_ARGS_BACKUP}")" --gateway-address "$1")"
  save_operator_log
  GATEWAY_PATCHED=1
  cmd "k -n ${OP_NS} patch deploy ${OP_DEPLOY} --type=json -p '[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/${i}/args\",\"value\":${args}}]'" &&
    operator_rollout
}
gateway_restore() {
  [[ "${GATEWAY_PATCHED}" -eq 1 && -s "${OP_ARGS_BACKUP}" ]] || return 0
  local i
  i="$(manager_index)"
  save_operator_log
  cmd "k -n ${OP_NS} patch deploy ${OP_DEPLOY} --type=json -p '[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/${i}/args\",\"value\":$(cat "${OP_ARGS_BACKUP}")}]'" || return 1
  GATEWAY_PATCHED=0
  operator_rollout
}

mail_scale() { # <replicas>
  cmd "k -n ${MAIL_NS} scale deploy/${MAIL_DEPLOY} --replicas=$1"
}

# probe_pod_create <namespace> <name> <image> <service label|-> <serviceaccount|-> [operator]: creates it, no wait.
# Probe pods that judge one another (a timeout next to its positive control) are created together, then waited for.
probe_pod_create() {
  local d
  d="$(debug_pod_json "$@")"
  DEBUG_PODS+=("$1/$2")
  printf '# manifest: %s\n' "${d}" >>"${EV}"
  printf '%s\n' "${d}" | k create -f - >/dev/null 2>"${TMP}/probe-pod.err" ||
    { note "  could not create pod $1/$2: $(head -c 300 "${TMP}/probe-pod.err" | tr '\n' ' ')"; return 1; }
  note "\$ k -n $1 create pod $2 (labels: ${4/#-/no ${SVC_LABEL}}${6:+, ${OP_POD_LABEL_KEY}=${OP_POD_LABEL_VALUE}, never Ready}, serviceaccount ${5/#-/default})"
}

# probe_pod_wait <namespace> <name> [operator]: Ready, or for the operator control (never Ready) ContainersReady.
probe_pod_wait() {
  cmd "k -n $1 wait --for=condition=$([[ "${3:-}" == operator ]] && echo ContainersReady || echo Ready) pod/$2 --timeout=120s"
}

probe_pod() { probe_pod_create "$@" && probe_pod_wait "$1" "$2" "${6:-}"; }

# A connect that times out proves a block only next to a positive control: a pod of the same kind, started at the same
# time, that does get through (Calico takes a few seconds to put a new pod's address into the far side's rules).
# blocked_ok <probe output> <control ok 0|1>
blocked_ok() { [[ "$1" == *TCP_TIMEOUT* && "$2" -eq 0 ]]; }
smtp_ok() { k -n "$1" exec "$2" -- python3 -c "${SMTP_PY}" "${MAIL_HOST}" "${MAIL_SMTP_PORT}" "${PROBE_CONNECT_S}" 2>/dev/null | grep -q '^SMTP_EHLO_OK'; }
tcp_ok() { k -n "$1" exec "$2" -- python3 -c "${PROBE_PY}" "$3" "$4" tcp "${PROBE_CONNECT_S}" 2>/dev/null | grep -q '^TCP_CONNECTED'; }
probe_pod_delete() { k -n "$1" delete pod "$2" --wait=false --grace-period=0 >/dev/null 2>&1; }

# bs_save_logs <namespace> <selector> <tag>: appends the logs since the run started to BS_LOGS/<tag>.log.
bs_save_logs() {
  mkdir -p "${BS_LOGS}" && chmod 700 "${BS_LOGS}"
  k -n "$1" logs -l "$2" --all-containers --prefix --since-time="${RUN_START_TS:-1970-01-01T00:00:00Z}" --tail=-1 --max-log-requests=20 \
    >>"${BS_LOGS}/$3.log" 2>&1
}
bs_save_deploy_logs() { # <namespace> <deployment> <tag>
  mkdir -p "${BS_LOGS}" && chmod 700 "${BS_LOGS}"
  k -n "$1" logs "deploy/$2" --all-containers --since-time="${RUN_START_TS:-1970-01-01T00:00:00Z}" >>"${BS_LOGS}/$3.log" 2>&1
}
bs_save_tenant_logs() { # <tenant>
  bs_save_logs "tenant-$1" "app.kubernetes.io/name=${HOOK_PROVISION_BP}" "svc-$1-${HOOK_PROVISION_BP}"
  bs_save_logs "tenant-$1" "app.kubernetes.io/name=${HOOK_INVITE_BP}" "svc-$1-${HOOK_INVITE_BP}"
}

tenant_events() { # <tenant>: this Tenant object's events as compact JSON {reason, type, count, message}
  # Matched by UID too: events outlive a deleted Tenant for an hour, so a same-named Tenant from an earlier run would add its own.
  local uid
  uid="$(k get tenant "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null)"
  k get events -A -o json 2>/dev/null | jq -c --arg t "$1" --arg u "${uid}" '[.items[]|select(.involvedObject.kind=="Tenant" and .involvedObject.name==$t and ($u=="" or .involvedObject.uid==$u))|{reason, type, count, message}]'
}

bs_password() { # <file>: a run-generated test password (20 characters) in a private file, registered
  LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 20 >"$1"
  chmod 600 "$1"
  bs_remember password "$(cat "$1")"
}
bs_fake_token() { LC_ALL=C tr -dc 'A-Za-z0-9_-' </dev/urandom 2>/dev/null | head -c 43; }

# setup_get <tenant> <token file>: GET on the link through the Gateway. SG_CODE; headers and body in TMP.
SG_CODE=""
setup_get() {
  local host="$1.${ROOT_DOMAIN}" url q=""
  [[ "${LINK_FORM}" == query ]] && q="?token=<token>"
  url="https://${host}${SETUP_PATH}"
  [[ "${LINK_FORM}" == query ]] && url+="?token=$(cat "$2")"
  printf '$ curl -sS -i --cacert "$CA" --resolve %s:443:127.0.0.1 "https://%s%s%s"\n' "${host}" "${host}" "${SETUP_PATH}" "${q}" >>"${EV}"
  SG_CODE="$(curl -sS --max-time 15 --cacert "${CA_FILE}" --resolve "${host}:443:127.0.0.1" -D "${TMP}/sg.h" -o "${TMP}/sg.b" \
    -w '%{http_code}' "${url}" 2>"${TMP}/sg.e")" || SG_CODE=curl-error
  { tr -d '\r' <"${TMP}/sg.h"; echo "    (body: $(wc -c <"${TMP}/sg.b") bytes; first lines:)"; head -20 "${TMP}/sg.b"; } | sed 's/^/    /' | bs_redact >>"${EV}"
  note "  -> ${SG_CODE}"
}

# setup_post <tenant> <token file> <password file>: the form POST, as a browser sends it. SP_CODE, SP_BODY.
SP_CODE="" SP_BODY=""
setup_post() {
  local host="$1.${ROOT_DOMAIN}"
  printf '$ curl -sS -X POST --data-urlencode token@<token file> --data-urlencode password@<password file> --cacert "$CA" --resolve %s:443:127.0.0.1 https://%s%s\n' \
    "${host}" "${host}" "${SETUP_PATH}" >>"${EV}"
  SP_CODE="$(curl -sS --max-time 30 -X POST --data-urlencode "token@$2" --data-urlencode "password@$3" --cacert "${CA_FILE}" \
    --resolve "${host}:443:127.0.0.1" -o "${TMP}/sp.b" -w '%{http_code}' "https://${host}${SETUP_PATH}" 2>"${TMP}/sp.e")" || SP_CODE=curl-error
  SP_BODY="$(jq -c . "${TMP}/sp.b" 2>/dev/null || head -c 200 "${TMP}/sp.b")"
  bs_note "  -> ${SP_CODE} ${SP_BODY}"
  # auth caps concurrent bcrypt work and answers 503 past it; our POSTs are sequential, so one retry is enough.
  # Bad tokens get 400 before any bcrypt, and no check here reads response times.
  if [[ "${SP_CODE}" == 503 && -z "${SP_RETRIED:-}" ]]; then
    note "  503 (the bcrypt concurrency cap): one retry in 2s"
    sleep 2
    SP_RETRIED=1 setup_post "$@"
  fi
}

# ---------------------------------------------------------------------------------------------------
# The group

# The bootstrap steps in run order, as "<evidence number> <function>". 70 (bs_setup) runs first, always.
BS_STEP_ORDER=("72 bs_order" "71 bs_secret" "73 bs_email" "75 bs_idempotency" "74 bs_setup_link" "76 bs_smoke"
  "77 bs_outage" "78 bs_resend" "79 bs_noinvite" "80 bs_netpol" "88 bs_client_identity" "81 bs_freeze" "85 bs_rbac"
  "83 bs_observability" "84 bs_quiet" "86 bs_timeline" "87 bs_teardown")
# What each step needs from earlier steps: 72 creates delta, kilo and golf; 73 reads the setup links; 74
# activates delta; 76, 77 and 78 create foxtrot and hotel and resend on kilo. 82 (bootstrap_log_report) runs
# after the groups, from main.
declare -A BS_STEP_NEEDS=([71]=72 [73]=72 [75]=72 [74]="72 73" [78]="72 73" [79]=72 [80]=77 [81]=76
  [83]="72 73 74 76 77 78" [84]=72 [86]="72 73 74 76 77 78" [87]=72)
BS_STEPS=""   # empty: every step; else " 72 73 ... " from bs_select_steps

# bs_select_steps <n,n,...>: the requested steps plus everything they need, always with 72 (the fixture
# Tenants) and 87 (teardown). Fails on a number that is no bootstrap step.
bs_select_steps() {
  local want=() queue n sel=" 72 87 " known=" 70 82 "
  for n in "${BS_STEP_ORDER[@]}"; do known+="${n%% *} "; done
  IFS=', ' read -r -a want <<<"$1"
  [[ ${#want[@]} -gt 0 ]] || { echo "bootstrap: name at least one step (evidence number 70 to 88)" >&2; return 1; }
  for n in "${want[@]}"; do
    [[ "${known}" == *" ${n} "* ]] || { echo "bootstrap: no step ${n}; steps:${known}" >&2; return 1; }
  done
  queue=("${want[@]}")
  while [[ ${#queue[@]} -gt 0 ]]; do
    n="${queue[0]}" queue=("${queue[@]:1}")
    [[ "${sel}" == *" ${n} "* ]] && continue
    sel+="${n} "
    # shellcheck disable=SC2206 # the needs are space-separated numbers
    queue+=(${BS_STEP_NEEDS[${n}]:-})
  done
  BS_STEPS="${sel}"
}
bs_step_on() { [[ -z "${BS_STEPS}" || "${BS_STEPS}" == *" $1 "* ]]; }

group_bootstrap() {
  BOOTSTRAP_RAN=1
  bs_setup || return 1
  [[ -n "${BS_STEPS}" ]] && note "bootstrap steps:$(printf ' %s' $(tr ' ' '\n' <<<"${BS_STEPS}" | sort -n | grep .)) (70 always; 82 after the groups)"
  local s
  for s in "${BS_STEP_ORDER[@]}"; do
    if bs_step_on "${s%% *}"; then "${s#* }"
    elif [[ "${s#* }" == bs_timeline ]]; then stop_status_watch   # the watch ends with the steps even when 86 is left out
    fi
  done
  mailpit_pf_stop
  return 0
}

bs_setup() {
  ev_open 70-bootstrap-setup.txt "Admin bootstrap preconditions: Mailpit, the onboarding API, the blueprints' hooks, a clean slate (bootstrap 36, 41, 51)"
  : >"${BS_VALUES}"
  chmod 600 "${BS_VALUES}"
  mkdir -p "${BS_LOGS}" && chmod 700 "${BS_LOGS}"
  BS_RUN_ID="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
  BS_T0="$(date -u +%s)"
  local t e ok hooks
  for t in "${BS_TENANTS[@]}"; do
    bs_remember email "$(bs_admin_email "${t}")"
    bs_remember name "${BS_FIRST[${t}]}"
    bs_remember name "${BS_LAST[${t}]}"
  done
  for e in $(k get tenants -o json 2>/dev/null | jq -r '.items[].spec.admin.email // empty'); do bs_remember email "${e}"; done
  for e in Ada Lovelace Zelda Quillfeather; do bs_remember name "${e}"; done
  note "run id ${BS_RUN_ID}: the admins are <tenant>-admin-<run id> at example.com, so Mailpit counts never mix runs"
  extract_ca || { check "setup" "root CA extracted" 1; return 1; }

  note "## Mailpit"
  cmd "k -n ${MAIL_NS} get deploy,svc,networkpolicy -o wide"
  [[ "$(k -n "${MAIL_NS}" get deploy "${MAIL_DEPLOY}" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)" == True ]]
  check "setup" "deploy/${MAIL_DEPLOY} in ${MAIL_NS} is Available" $? || return 1
  mailpit_pf_start
  printf '$ %s\n' "k -n ${MAIL_NS} port-forward svc/${MAIL_SVC} :${MAIL_UI_PORT}   # in the background until the group ends; then curl /api/v1/messages" >>"${EV}"
  mail_list | jq -e '.messages|type=="array"' >/dev/null 2>&1
  check "setup" "the Mailpit API answers through a port-forward (local port ${MP_PORT:-none})" $? || return 1

  note "## the onboarding fields of the CRDs"
  ok=0
  k get crd serviceblueprints.tlm.quantaspace.com -o json | jq -e '[.spec.versions[]|select(.storage)][0].schema.openAPIV3Schema.properties.spec.properties|
    has("onboarding") and has("generatedSecrets") and has("platformEgress")' >/dev/null || ok=1
  k get crd tenants.tlm.quantaspace.com -o json | jq -e '[.spec.versions[]|select(.storage)][0].schema.openAPIV3Schema.properties.status.properties|
    has("inviteResendHandled") and has("adminProvisioned") and has("invitationSent") and has("adminActivated")' >/dev/null || ok=1
  k get crd extendednamespaces.tlm.quantaspace.com -o json | jq -e '[.spec.versions[]|select(.storage)][0].schema.openAPIV3Schema.properties.spec.properties|
    has("mailEgress") and has("operatorAccess")' >/dev/null || ok=1
  printf '$ %s\n' "k get crd serviceblueprints,tenants,extendednamespaces.tlm.quantaspace.com -o json | jq <the onboarding fields in the storage schema>" >>"${EV}"
  check "setup" "the CRDs carry onboarding, generatedSecrets, platformEgress, inviteResendHandled, mailEgress and operatorAccess" "${ok}" || return 1

  note "## the hooks the catalog declares (read from the blueprints, never assumed)"
  hooks="$(k get serviceblueprints -o json | jq -c "${JQ_HOOKS}")"
  printf '$ %s\n' "k get serviceblueprints -o json | jq \"\${JQ_HOOKS}\"" >>"${EV}"
  jq . <<<"${hooks}" | tee -a "${EV}" >/dev/null
  jq -e '(.provision|length==1) and (.invite|length==1) and (.status|length==1)' <<<"${hooks}" >/dev/null
  check "setup" "exactly one blueprint declares each of provisionAdmin, inviteAdmin and adminStatus" $? || return 1
  HOOK_PROVISION_BP="$(jq -r '.provision[0].bp' <<<"${hooks}")" HOOK_PROVISION_PATH="$(jq -r '.provision[0].path' <<<"${hooks}")"
  HOOK_PORT="$(jq -r '.provision[0].port' <<<"${hooks}")" SETUP_PATH="$(jq -r '.provision[0].setupPath' <<<"${hooks}")"
  HOOK_INVITE_BP="$(jq -r '.invite[0].bp' <<<"${hooks}")" HOOK_INVITE_PATH="$(jq -r '.invite[0].path' <<<"${hooks}")"
  HOOK_STATUS_PATH="$(jq -r '.status[0].path' <<<"${hooks}")"
  mapfile -t MAIL_BPS < <(jq -r '.mail[]' <<<"${hooks}")
  jq -e '.provision[0]|.bp=="auth" and .path=="/users" and .setupPath=="/setup" and .port==8443' <<<"${hooks}" >/dev/null &&
    jq -e '.invite[0]|.bp=="notification" and .path=="/welcome"' <<<"${hooks}" >/dev/null &&
    jq -e '.status[0]|.bp=="auth" and .path=="/users/status"' <<<"${hooks}" >/dev/null
  check "setup" "nexus hooks as the default catalog sets them: auth POST /users (setupPath /setup) and GET /users/status, notification POST /welcome" $?
  jq -e '[.secrets[]|select(.bp=="auth" and .name=="auth-jwt" and .key=="JWT_SECRET")]|length==1' <<<"${hooks}" >/dev/null
  check "bootstrap 6" "the auth blueprint lists {name: auth-jwt, key: JWT_SECRET} in generatedSecrets" $?
  GEN_BP=auth GEN_SECRET=auth-jwt GEN_KEY=JWT_SECRET
  jq -e '.mail==["notification"]' <<<"${hooks}" >/dev/null
  check "bootstrap 41" "only the notification blueprint declares platformEgress: [mail]" $? "mail senders: ${MAIL_BPS[*]:-none}"

  note "## the operator's --gateway-address (bootstrap 13 replaces it for one case)"
  cmd "k -n ${OP_NS} get deploy ${OP_DEPLOY} -o json | jq -c '.spec.template.spec.containers[]|select(.name==\"manager\")|.args'"
  k -n "${OP_NS}" get deploy "${OP_DEPLOY}" -o json | jq -e '[.spec.template.spec.containers[]|select(.name=="manager")|.args[]|select(startswith("--gateway-address="))]|length==1' >/dev/null
  check "setup" "the tenant operator has exactly one --gateway-address argument" $?

  note "## a clean slate: bootstrap Tenants and probe pods of an earlier run"
  bs_delete_tenants
  k delete pods -A -l "${PROBE_LABEL}=true" --wait=false >/dev/null 2>&1
  start_status_watch
  note "  watching every version of the Tenants labelled ${BS_LABEL}=true (raw copy private; the timeline is in 86-status-timeline.txt)"
  return 0
}

# bootstrap 12, 14, 15, 20, 22: three Tenants bootstrap side by side.
bs_order() {
  ev_open 72-bootstrap-order.txt "Bootstrap after TenantReady, one admin per Tenant, status per step, two Tenants independent (bootstrap 12, 14, 15, 19, 20, 22)"
  bs_create "bootstrap 14" "${B_FREE}" free '{}'
  bs_create "bootstrap 20" "${B_SUB}" subscription '{}'
  bs_create "bootstrap 33" "${B_NOINV}" free "$(jq -c '. + {notification:{enabled:false},redis:{enabled:false}}' <<<"${BS_MIN_FEATURES}")"
  local t line
  for t in "${B_FREE}" "${B_SUB}"; do
    wait_until "${READY_TIMEOUT}" "Tenant ${t} Ready with invitationSent" tenant_is "${t}" '.status.invitationSent==true'
  done
  wait_until "${READY_TIMEOUT}" "Tenant ${B_NOINV} AdminProvisioned InvitationNotSent" reason_is "${B_NOINV}" InvitationNotSent
  for t in "${B_FREE}" "${B_SUB}"; do
    note "## ${t}"
    bs_status "${t}"
    tenant_is "${t}" "${JQ_SETTLED_PENDING}"
    bs_check "bootstrap 15" "${t}: adminProvisioned and invitationSent true, adminActivated false, AdminProvisioned True/InvitationSent, Ready, TenantReady True, observedGeneration current" $?
    line="$(record_pg_users "${t}")"
    users_row_ok "${line}" pending true false no
    bs_check "bootstrap 14" "${t}: exactly one user, the admin, with role workspace-admin, state pending and no password hash" $? "${line}"
    users_row_ok "${line}" pending true false yes
    bs_check "bootstrap 22" "${t}: the setup token row expires 72h after it was created (expires_at - created_at, +-${SETUP_TTL_SLACK}s)" $? "${line}"
    wait_until 60 "Secret ${INVITE_SECRET} removed from tenant-${t} after the invite" bash -c "! kubectl --context ${CONTEXT} -n tenant-${t} get secret ${INVITE_SECRET} >/dev/null 2>&1"
    bs_check "bootstrap 15" "${t}: the transient Secret ${INVITE_SECRET} is deleted once invitationSent is recorded" $?
  done
  note "## bootstrap 20: each Tenant's hook calls land in its own namespace"
  scrape_now "tenant-${B_FREE}" "tenant-${B_SUB}"
  local q res bad missing
  for q in "POST ${HOOK_PROVISION_PATH}" "POST ${HOOK_INVITE_PATH}"; do
    # scrape_now waits for every Ready pod's target; we still give a just-discovered pod a few scrapes.
    wait_until 90 "${q} series for ${B_FREE} and ${B_SUB}" hook_series_for "${q% *}" "${q#* }" "${B_FREE}" "${B_SUB}"
    printf '$ %s\n' "promq 'sum by (namespace, tenant) (http_requests_total{method=\"${q% *}\",route=\"${q#* }\"})'" >>"${EV}"
    res="$(promq "sum by (namespace, tenant) (http_requests_total{method=\"${q% *}\",route=\"${q#* }\"})" | jq -r '.data.result[]|"\(.metric.namespace) \(.metric.tenant) \(.value[1])"')"
    note "${res:-  (no series)}"
    bad="$(awk '$1 != "tenant-" $2' <<<"${res}" | grep -c .)"
    missing=""
    for t in "${B_FREE}" "${B_SUB}"; do grep -q "^tenant-${t} ${t} " <<<"${res}" || missing+="${t} "; done
    [[ "${bad}" -eq 0 && -z "${missing}" ]]
    bs_check "bootstrap 20" "${q}: series for ${B_FREE} and ${B_SUB}, each only in its own namespace" $? "${bad} series in another namespace; no series for: ${missing:-none}"
  done
  note "The ordering and per-step status (bootstrap 12, 15, 19) are judged on the full watch timeline in 86-status-timeline.txt."
}

# bootstrap 6 to 11: the generated Secret, on every Tenant that applies the auth blueprint.
bs_secret() {
  ev_open 71-generated-secret.txt "The generated Secret ${GEN_SECRET}: created once, by the blueprint, owned by the Tenant, read by auth (bootstrap 6, 9, 10, 11)"
  local t ns fp uid j child_ts sec_ts env hits rel vals
  for t in "${B_FREE}" "${B_SUB}" "${B_NOINV}"; do
    ns="tenant-${t}"
    note "## ${t}"
    printf '$ %s\n' "secret_fp ${ns} ${GEN_SECRET} ${GEN_KEY}   # k get secret -o json | jq .data[key] | base64 -d | wc -c / sha256sum; the value is never printed" >>"${EV}"
    fp="$(secret_fp "${ns}" "${GEN_SECRET}" "${GEN_KEY}")"
    note "  ${fp}"
    [[ "$(fp_field "${fp}" keys)" == "${GEN_KEY}" && "$(fp_field "${fp}" bytes)" == 43 && "$(fp_field "${fp}" alphabet)" == base64url ]]
    bs_check "bootstrap 6" "${t}: ${GEN_SECRET} has one key ${GEN_KEY}, 43 characters of base64url (32 random bytes, no padding)" $?
    uid="$(tenant_json "${t}" | jq -r .metadata.uid)"
    printf '$ %s\n' "k -n ${ns} get secret ${GEN_SECRET} -o json | jq -e \"\${JQ_GEN_SECRET_META}\" --arg t ${t} --arg uid ${uid} --arg bp ${GEN_BP} --arg key ${GEN_KEY}" >>"${EV}"
    j="$(k -n "${ns}" get secret "${GEN_SECRET}" -o json 2>/dev/null)"
    jq -c '{labels: .metadata.labels, ownerReferences: .metadata.ownerReferences}' <<<"${j}" | tee -a "${EV}" >/dev/null
    jq -e --arg t "${t}" --arg uid "${uid}" --arg bp "${GEN_BP}" --arg key "${GEN_KEY}" "${JQ_GEN_SECRET_META}" <<<"${j}" >/dev/null
    bs_check "bootstrap 9" "${t}: type Opaque, the generated-Secret labels, and one owner reference: Tenant ${t} with controller true" $?
    j=""
    jwt_remember "${t}"
    sec_ts="$(fp_field "${fp}" created)"
    child_ts="$(child_json "${t}" "${GEN_BP}" | jq -r '.metadata.creationTimestamp // ""')"
    note "  ${GEN_SECRET} created ${sec_ts}; ${GEN_BP} child CR created ${child_ts:-?}"
    [[ -n "${child_ts}" && "$(epoch "${sec_ts}")" -le "$(epoch "${child_ts}")" ]]
    bs_check "bootstrap 10" "${t}: the Secret was created no later than the ${GEN_BP} child CR" $?
    printf '$ %s\n' "k -n ${ns} get deploy ${GEN_BP} -o json | jq -c '[.spec.template.spec.containers[].env[]?|select(.name==\"${GEN_KEY}\")]'" >>"${EV}"
    env="$(k -n "${ns}" get deploy "${GEN_BP}" -o json | jq -c --arg k "${GEN_KEY}" '[.spec.template.spec.containers[].env[]?|select(.name==$k)]')"
    note "  ${env}"
    jq -e --arg s "${GEN_SECRET}" --arg k "${GEN_KEY}" "${JQ_GEN_ENV}" <<<"${env}" >/dev/null
    local env_ok=$?
    bs_check "bootstrap 10" "${t}: the ${GEN_BP} pod spec takes ${GEN_KEY} only from the ${GEN_SECRET} secretKeyRef (one entry, no literal value, not optional)" "${env_ok}" \
      "entries=$(jq -r length <<<"${env}") literal=$(jq -r '[.[]|has("value")]|any' <<<"${env}") optional=$(jq -r '.[0].valueFrom.secretKeyRef.optional // "unset"' <<<"${env}")"
    printf '$ %s\n' "k -n ${ns} exec deploy/${GEN_BP} -- printenv ${GEN_KEY} | wc -c   # the length only" >>"${EV}"
    local len
    len="$(k -n "${ns}" exec deploy/"${GEN_BP}" -- printenv "${GEN_KEY}" 2>/dev/null | wc -c | tr -d ' ')"
    note "  ${len}"
    if [[ "${len}" == 44 ]]; then
      check "bootstrap 10" "${t}: the running ${GEN_BP} pod has ${GEN_KEY} set, 43 characters plus the newline" 0
    else
      printf '$ %s\n' "k -n ${ns} logs deploy/${GEN_BP} | grep -cE '\"jwt_key_loaded\": ?true'   # printenv gave '${len}': the image may have no printenv" >>"${EV}"
      hits="$(k -n "${ns}" logs deploy/"${GEN_BP}" 2>/dev/null | grep -cE '"jwt_key_loaded": ?true')"
      note "  ${hits}"
      [[ "${env_ok}" -eq 0 && "${hits}" -ge 1 ]]
      check "bootstrap 10" "${t}: the running ${GEN_BP} pod has the key, shown by two facts as the image is distroless (no printenv): its pod spec takes ${GEN_KEY} only from the ${GEN_SECRET} secretKeyRef, and it logs \"jwt_key_loaded\": true" $? \
        "secretKeyRef only: $([[ "${env_ok}" -eq 0 ]] && echo yes || echo no); jwt_key_loaded lines: ${hits}; printenv gave '${len}'"
    fi
    note "  bootstrap 11: the value nowhere outside the Secret: Tenant, child CR, Helm values"
    printf '$ %s\n' "{ k get tenant ${t} -o json; k -n ${ns} get <${GEN_BP} kind> ${GEN_BP} -o json; helm -n ${ns} get values <each release> -a -o json; } | leak_scan (jwt, jwt64)" >>"${EV}"
    vals="${BS_LOGS}/objects-${t}.json"
    { tenant_json "${t}"; child_json "${t}" "${GEN_BP}"; } >"${vals}" 2>/dev/null
    for rel in $(helm --kube-context "${CONTEXT}" -n "${ns}" list -o json 2>/dev/null | jq -r '.[].name'); do
      helm --kube-context "${CONTEXT}" -n "${ns}" get values "${rel}" -a -o json >>"${vals}" 2>/dev/null
      echo >>"${vals}"
    done
    note "  helm releases in ${ns}: $(helm --kube-context "${CONTEXT}" -n "${ns}" list -q 2>/dev/null | tr '\n' ' ')"
    hits="$(leak_scan "${vals}" | grep -E ' (jwt|jwt64)$' | wc -l)"
    note "  hits: ${hits}"
    [[ "${hits}" -eq 0 && -s "${vals}" ]]
    bs_check "bootstrap 11" "${t}: no ${GEN_KEY} value in the Tenant, the child CR or the Helm release values" $?
  done
}

# bootstrap 23, 28, 30, 32: one welcome email per Tenant, with the right content.
bs_email() {
  ev_open 73-welcome-email.txt "The welcome email in Mailpit: recipient, subject, first name, tenant URL, setup link (bootstrap 22, 23, 28, 30, 32)"
  local t id ids other
  for t in "${B_FREE}" "${B_SUB}"; do
    note "## ${t}"
    wait_until 60 "one message to the admin of ${t}" mail_count_is "${t}" 1
    record_mail_count "bootstrap 30" "${t}" 1 "(the Tenant's one welcome email)"
    ids="$(mail_ids "$(bs_admin_email "${t}")")"
    id="$(head -1 <<<"${ids}")"
    read_welcome "${t}" "${id}"
    bs_check "bootstrap 30" "${t}: To the admin only, Subject \"Welcome to ${PRODUCT_NAME}\", the first name, the tenant URL $(tenant_url "${t}"), the link and its expiry" \
      "$([[ -z "${WELCOME_FAULTS}" ]]; echo $?)" "faults: ${WELCOME_FAULTS}"
    [[ -n "${WELCOME_LINK}" && "$(link_form "${WELCOME_LINK}")" == "${LINK_FORM}" && " ${WELCOME_FAULTS} " != *" link-host "* ]]
    bs_check "bootstrap 23" "${t}: one setup link, https://${t}.${ROOT_DOMAIN}${SETUP_PATH}$([[ ${LINK_FORM} == query ]] && echo '?' || echo '#')token=<token>, on the host of status.url" $?
    token_ok "$(cat "${BS_TOK[${t}]:-/dev/null}" 2>/dev/null)"
    bs_check "bootstrap 22" "${t}: the token is 43 characters of base64url ($(tok_show "$(cat "${BS_TOK[${t}]:-/dev/null}" 2>/dev/null)"))" $?
    [[ " ${WELCOME_FAULTS} " != *" password "* ]]
    bs_check "bootstrap 28" "${t}: the email holds no password assignment" $?
  done
  note "## bootstrap 32: per recipient, and nothing crosses Tenants"
  for t in "${B_FREE}" "${B_SUB}"; do
    other="${B_SUB}"; [[ "${t}" == "${B_SUB}" ]] && other="${B_FREE}"
    for id in $(mail_ids "$(bs_admin_email "${t}")"); do
      mailpit_api "/api/v1/message/${id}" | jq -r '.Text // ""' | grep -qF "${other}.${ROOT_DOMAIN}" && { check "bootstrap 32" "the message to ${t}'s admin names ${other}'s host" 1; continue 2; }
    done
    check "bootstrap 32" "no message to ${t}'s admin names ${other}'s host" 0
  done
  record_mail_count "bootstrap 33" "${B_NOINV}" 0 "(no invite hook applies to it)"
}

# bootstrap 7, 8, 16, 17 (after invitationSent), 32: forced reconciles, restarts and a plan change change nothing.
bs_idempotency() {
  ev_open 75-idempotency.txt "Settled Tenants: reconciles, operator restart, pod restarts and a plan change send nothing and write nothing (bootstrap 7, 8, 16, 17, 32)"
  local t rv_ours rv_now n
  declare -A FP0=() USERS0=() WELCOME0=() ROW0=()
  scrape_now "tenant-${B_FREE}" "tenant-${B_SUB}"
  IDEM_T0="$(date -u +%s)"   # idem_after counts every hook call after this, over every pod (prom_increase)
  note "  baseline at ${IDEM_T0}; the totals below are for the record, the checks use prom_increase from here"
  for t in "${B_FREE}" "${B_SUB}"; do
    FP0[$t]="$(secret_fp "tenant-${t}" "${GEN_SECRET}" "${GEN_KEY}")"
    USERS0[$t]="$(prom_rec "$(http_count "${t}" POST "${HOOK_PROVISION_PATH}")")"
    WELCOME0[$t]="$(prom_rec "$(http_count "${t}" POST "${HOOK_INVITE_PATH}")")"
    ROW0[$t]="$(record_pg_users "${t}")"
    note "  ${t}: ${GEN_SECRET} uid $(fp_field "${FP0[$t]}" uid) rv $(fp_field "${FP0[$t]}" rv) sha256 $(fp_sha "${FP0[$t]}")"
  done

  note "## bootstrap 16: three forced reconciles each (label, annotation, label); the operator writes nothing after our own write"
  for t in "${B_FREE}" "${B_SUB}"; do
    for n in 1 2 3; do
      if [[ "${n}" -eq 2 ]]; then rv_ours="$(touch_tenant "${t}" annotation "${BS_RUN_ID}-${n}")"; else rv_ours="$(touch_tenant "${t}" label "${BS_RUN_ID}-${n}")"; fi
      sleep "${RECONCILE_SETTLE}"
      rv_now="$(tenant_rv "${t}")"
      [[ -n "${rv_ours}" && "${rv_now}" == "${rv_ours}" ]]
      check "bootstrap 16" "${t} reconcile ${n}: resourceVersion ${rv_now} is our own write's ${rv_ours} after ${RECONCILE_SETTLE}s" $?
    done
  done
  idem_after "bootstrap 16" "after the forced reconciles" FP0

  note "## bootstrap 17 (third point, after invitationSent) and bootstrap 7: restart the tenant operator"
  local rvs0 rvs1
  rvs0="$(for t in "${B_FREE}" "${B_SUB}"; do echo "${t} $(tenant_rv "${t}")"; done)"
  restart_operator
  check "bootstrap 17" "the tenant operator pod was replaced" $?
  sleep "${RESTART_SETTLE}"
  rvs1="$(for t in "${B_FREE}" "${B_SUB}"; do echo "${t} $(tenant_rv "${t}")"; done)"
  note "  resourceVersions before: $(tr '\n' ' ' <<<"${rvs0}") after ${RESTART_SETTLE}s: $(tr '\n' ' ' <<<"${rvs1}")"
  [[ "${rvs0}" == "${rvs1}" ]]
  check "bootstrap 17" "neither Tenant was written in the ${RESTART_SETTLE}s after the restart" $?
  idem_after "bootstrap 17" "after the operator restart" FP0

  note "## bootstrap 32: restart the notification pods"
  for t in "${B_FREE}" "${B_SUB}"; do
    bs_save_tenant_logs "${t}"
    cmd "k -n tenant-${t} delete pod -l app.kubernetes.io/name=${HOOK_INVITE_BP} --wait=true"
    cmd "k -n tenant-${t} rollout status deploy/${HOOK_INVITE_BP} --timeout=180s"
  done
  sleep "${RECONCILE_SETTLE}"
  idem_after "bootstrap 32" "after the notification pod restart" FP0

  note "## bootstrap 7: delete the ${GEN_BP} pods of ${B_FREE}"
  bs_save_tenant_logs "${B_FREE}"
  cmd "k -n tenant-${B_FREE} delete pod -l app.kubernetes.io/name=${GEN_BP} --wait=true"
  cmd "k -n tenant-${B_FREE} rollout status deploy/${GEN_BP} --timeout=180s"
  idem_after "bootstrap 7" "after the ${GEN_BP} pod delete" FP0

  note "## bootstrap 7, 32: plan change ${B_FREE} free -> subscription"
  cmd "k patch tenant ${B_FREE} --type=merge -p '{\"spec\":{\"plan\":\"subscription\"}}'"
  wait_until "${READY_TIMEOUT}" "Tenant ${B_FREE} Ready on subscription" tenant_ready "${B_FREE}"
  sleep "${RECONCILE_SETTLE}"
  idem_after "bootstrap 32" "after the plan change" FP0

  note "## bootstrap 8: delete ${GEN_SECRET} in tenant-${B_FREE}; the next reconcile creates a new value and auth isn't restarted"
  local pods0 pods1 fp1
  pods0="$(k -n "tenant-${B_FREE}" get pods -l "app.kubernetes.io/name=${GEN_BP}" -o jsonpath='{range .items[*]}{.metadata.name}={.status.containerStatuses[0].restartCount} {end}')"
  cmd "k -n tenant-${B_FREE} delete secret ${GEN_SECRET}"
  local back_within=120
  case "${AC8_TRIGGER}" in
    requeue)
      back_within=360
      note "  trigger: none; we wait up to 6 minutes for the operator's 5 minute requeue (E2E_AC8_TRIGGER=requeue)" ;;
    *)
      note "  trigger: a label touch (${TOUCH_LABEL}); the Tenant controller's predicate passes label changes, not annotations"
      touch_tenant "${B_FREE}" label "${BS_RUN_ID}-recreate" >/dev/null ;;
  esac
  wait_until "${back_within}" "${GEN_SECRET} back in tenant-${B_FREE}" bash -c "kubectl --context ${CONTEXT} -n tenant-${B_FREE} get secret ${GEN_SECRET} -o name >/dev/null 2>&1"
  check "bootstrap 8" "${GEN_SECRET} is back within ${back_within}s (trigger: ${AC8_TRIGGER})" $?
  fp1="$(secret_fp "tenant-${B_FREE}" "${GEN_SECRET}" "${GEN_KEY}")"
  note "  before: uid $(fp_field "${FP0[${B_FREE}]}" uid) sha256 $(fp_sha "${FP0[${B_FREE}]}")"
  note "  after:  uid $(fp_field "${fp1}" uid) sha256 $(fp_sha "${fp1}") bytes $(fp_field "${fp1}" bytes)"
  [[ -n "$(fp_field "${fp1}" uid)" && "$(fp_field "${fp1}" uid)" != "$(fp_field "${FP0[${B_FREE}]}" uid)" &&
    "$(fp_sha "${fp1}")" != "$(fp_sha "${FP0[${B_FREE}]}")" && "$(fp_field "${fp1}" bytes)" == 43 ]]
  check "bootstrap 8" "a new ${GEN_SECRET} with a new uid and a new 43-character value" $?
  jwt_remember "${B_FREE}"
  sleep "${RECONCILE_SETTLE}"
  pods1="$(k -n "tenant-${B_FREE}" get pods -l "app.kubernetes.io/name=${GEN_BP}" -o jsonpath='{range .items[*]}{.metadata.name}={.status.containerStatuses[0].restartCount} {end}')"
  note "  ${GEN_BP} pods and restart counts before: ${pods0} after: ${pods1}"
  [[ -n "${pods0}" && "${pods0}" == "${pods1}" ]]
  check "bootstrap 8" "TLM did not restart ${GEN_BP}: the same pods with the same restart counts" $?
}

# idem_after <label> <when> <fp map>: the Secret, the rows and the mail counts of both settled Tenants are what they
# were, and no hook call happened since IDEM_T0. A counter that drops to 0 because we restarted or deleted its
# pod is no call; a call to a new pod is one (prom_increase). Only an increase fails.
idem_after() {
  local ac="$1" when="$2" t fp u w line
  local -n fpm="$3"
  scrape_now "tenant-${B_FREE}" "tenant-${B_SUB}"
  for t in "${B_FREE}" "${B_SUB}"; do
    fp="$(secret_fp "tenant-${t}" "${GEN_SECRET}" "${GEN_KEY}")"
    [[ "$(fp_field "${fp}" uid) $(fp_field "${fp}" rv) $(fp_sha "${fp}")" == "$(fp_field "${fpm[$t]}" uid) $(fp_field "${fpm[$t]}" rv) $(fp_sha "${fpm[$t]}")" ]]
    check "bootstrap 7" "${t} ${when}: ${GEN_SECRET} keeps its uid, resourceVersion and value hash" $?
    u="$(prom_increase "${IDEM_T0}" "$(http_sel "${t}" POST "${HOOK_PROVISION_PATH}")")"
    w="$(prom_increase "${IDEM_T0}" "$(http_sel "${t}" POST "${HOOK_INVITE_PATH}")")"
    [[ "${u}" == 0 && "${w}" == 0 ]]
    check "${ac}" "${t} ${when}: no provisionAdmin or inviteAdmin call since the baseline, over every pod (POST ${HOOK_PROVISION_PATH} +${u}, POST ${HOOK_INVITE_PATH} +${w})" $?
    line="$(record_pg_users "${t}")"
    users_row_ok "${line}" pending true false no
    check "${ac}" "${t} ${when}: still one pending admin" $?
    record_mail_count "bootstrap 32" "${t}" 1 "${when}"
  done
}

# bootstrap 21, 24 to 27, 29, 31: the link from the email, through the Gateway, on delta.
bs_setup_link() {
  ev_open 74-setup-link.txt "From the email to an active admin: the setup page, POST /setup, single use, activation (bootstrap 21, 24, 25, 26, 27, 29, 31)"
  local t="${B_FREE}" ns="tenant-${B_FREE}" s out line weak="${TMP}/pw-weak" pw="${TMP}/pw-${B_FREE}" fake="${TMP}/tok-fake" t0 s0 s1 o0 o1
  note "## bootstrap 21, 29: the internal hooks have no route"
  expect_envoy_404 "bootstrap 21" "${t}" POST "${HOOK_PROVISION_PATH}"
  expect_envoy_404 "bootstrap 21" "${t}" GET "${HOOK_STATUS_PATH}"
  expect_envoy_404 "bootstrap 29" "${t}" POST "${HOOK_INVITE_PATH}"
  note "## bootstrap 21, 29: without a client certificate, TLS refuses (from the workspace pod, allowed by allow-same-namespace)"
  for s in "${HOOK_PROVISION_BP}" "${HOOK_INVITE_BP}"; do
    out="$(cmd "k -n ${ns} exec deploy/workspace -- python3 -c \"\$PROBE_PY\" ${s}.${ns}.svc.cluster.local ${HOOK_PORT} tls")"
    [[ "${out}" == *TLS_FAILED* || "${out}" == *TLS_CLOSED_NO_DATA* ]]
    check "$([[ ${s} == "${HOOK_INVITE_BP}" ]] && echo 'bootstrap 29' || echo 'bootstrap 21')" "${s}:${HOOK_PORT} refuses a client without a certificate at TLS" $? "${out##*$'\n'}"
  done

  note "## bootstrap 27: GET on the link through the Gateway"
  setup_get "${t}" "${BS_TOK[${t}]}"
  [[ "${SG_CODE}" == 200 ]] && setup_headers_ok "${TMP}/sg.h" "${BS_TOK[${t}]}"
  bs_check "bootstrap 27" "200 with Cache-Control no-store, Referrer-Policy no-referrer, the setup page CSP, nosniff, and no token in any header" $? "code ${SG_CODE}; faults: ${HDR_FAULTS}"
  out="$(form_ok "${TMP}/sg.b" "${BS_TOK[${t}]}" 2>&1)"
  note "  ${out}"
  form_ok "${TMP}/sg.b" "${BS_TOK[${t}]}" >/dev/null 2>&1
  bs_check "bootstrap 27" "auth's HTML form: a password input and the token in one hidden field (${LINK_FORM} link)" $?

  note "## bootstrap 24: a weak password is refused and leaves the token valid"
  printf '%s' short >"${weak}"
  setup_post "${t}" "${BS_TOK[${t}]}" "${weak}"
  [[ "${SP_CODE}" == 400 && "${SP_BODY}" == '{"error":"weak_password"}' ]]
  bs_check "bootstrap 24" "POST ${SETUP_PATH} with a 5-byte password: 400 {\"error\":\"weak_password\"}" $? "${SP_CODE} ${SP_BODY}"
  line="$(record_pg_users "${t}")"
  users_row_ok "${line}" pending true false no
  check "bootstrap 24" "the admin is still pending, without a hash, and the token unused" $?

  note "## bootstrap 24, 31: the link's token and a run-generated password"
  bs_password "${pw}"
  t0=${SECONDS}
  setup_post "${t}" "${BS_TOK[${t}]}" "${pw}"
  [[ "${SP_CODE}" == 200 && "${SP_BODY}" == '{"state":"active"}' ]]
  bs_check "bootstrap 24" "POST ${SETUP_PATH} through the tenant route: 200 {\"state\":\"active\"}" $? "${SP_CODE} ${SP_BODY}"
  line="$(record_pg_users "${t}")"
  users_row_ok "${line}" active false true no
  check "bootstrap 24" "the admin is active, password_hash is set, the token row is used" $? "${line}"

  note "## bootstrap 25: the same token again, and a made-up one"
  setup_post "${t}" "${BS_TOK[${t}]}" "${pw}"
  o0="${SP_CODE} ${SP_BODY}"
  [[ "${o0}" == '400 {"error":"invalid_token"}' ]]
  bs_check "bootstrap 25" "the used token: 400 {\"error\":\"invalid_token\"}" $? "${o0}"
  bs_fake_token >"${fake}"
  bs_remember token "$(cat "${fake}")"
  setup_post "${t}" "${fake}" "${pw}"
  o1="${SP_CODE} ${SP_BODY}"
  [[ "${o1}" == "${o0}" ]]
  bs_check "bootstrap 25" "a made-up token gets the same answer, so the two can't be told apart" $? "${o1}"
  line="$(record_pg_users "${t}")"
  users_row_ok "${line}" active false true no
  check "bootstrap 25" "the refusals changed nothing" $?
  note "  The expired-token case is the store contract suite's (bootstrap 25, injected clock); kind can't wait 72h."

  note "## bootstrap 26: adminActivated reaches the Tenant through the adminStatus poll"
  local invited limit
  invited="$(epoch "$(tenant_json "${t}" | jq -r '.status.invitationSentAt // ""')")"
  limit="$(activation_limit $(($(date -u +%s) - invited)))"
  [[ "${invited}" -gt 0 ]] || limit="${ACTIVATION_SECONDS}"   # no invitationSentAt: don't grant the 10 minute maximum
  wait_until "${limit}" "adminActivated on ${t}" tenant_is "${t}" '.status.adminActivated==true'
  bs_check "bootstrap 26" "status.adminActivated true $((SECONDS - t0))s after the setup (limit ${limit}s: one poll interval, $((($(date -u +%s) - invited) / 60)) min after the invitation)" $?
  reason_is "${t}" AdminActivated
  check "bootstrap 26" "AdminProvisioned reason AdminActivated" $?
  bs_status "${t}"
  scrape_now "${ns}" operator
  s0="$(date -u +%s)"
  sleep "${POLL_FLAT_SECONDS}"
  scrape_now "${ns}" operator
  s1="$(prom_increase "${s0}" "$(http_sel "${t}" GET "${HOOK_STATUS_PATH}")")"
  [[ "${s1}" == 0 ]]
  check "bootstrap 26" "the operator stopped polling: GET ${HOOK_STATUS_PATH} rose by 0 over ${POLL_FLAT_SECONDS}s, over every pod" $? "+${s1}"
  note "  bootstrap 31: the run above goes from the Mailpit message (73-welcome-email.txt) to adminActivated true."
}

# bootstrap 13, 17 (before the provision call), 19, 56 (accepted before provisioning).
bs_smoke() {
  ev_open 76-smoke-check.txt "The smoke check gates the bootstrap; an operator restart before the provision call (bootstrap 13, 17, 19, 56)"
  local t="${B_SMOKE}" line u
  note "## test-only patch: --gateway-address=127.0.0.1:1, a closed port, so GET https://${t}.${ROOT_DOMAIN}${SETUP_PATH} fails"
  gateway_patch 127.0.0.1:1
  check "bootstrap 13" "the operator runs with the test-only --gateway-address" $? || return 0
  bs_create "bootstrap 13" "${t}" free "${BS_MIN_FEATURES}"
  wait_until "${READY_TIMEOUT}" "Tenant ${t} TenantReady" tenant_ready "${t}"
  wait_until 180 "AdminProvisioned SmokeCheckFailed on ${t}" reason_is "${t}" SmokeCheckFailed
  bs_check "bootstrap 13" "AdminProvisioned False, reason SmokeCheckFailed" $?
  bs_status "${t}"
  tenant_is "${t}" '(.status.adminProvisioned // false)==false and .status.phase=="Ready" and ([.status.conditions[]?|select(.type=="TenantReady" and .status=="True")]|length==1) and
    ([.status.conditions[]?|select(.type=="AdminProvisioned" and .status=="False" and (.message // "")!="")]|length==1)'
  check "bootstrap 19" "while the check fails: adminProvisioned unset, phase Ready, TenantReady True, a message naming the failure" $?
  scrape_now "tenant-${t}" operator
  u="$(prom_increase "${BS_T0}" "$(http_sel "${t}" POST "${HOOK_PROVISION_PATH}")")"
  [[ "${u}" == 0 ]]
  check "bootstrap 13" "auth's POST ${HOOK_PROVISION_PATH} counter for ${t} rose by 0 since the group started, over every pod" $? "+${u}"
  u="$(prom_increase "${BS_T0}" "tlm_onboarding_steps_total{tenant=\"${t}\",step=\"smoke_check\",result!=\"success\"}")"
  counter_rose 0 "${u}" 1
  check "bootstrap 13" "tlm_onboarding_steps_total{step=smoke_check} counts the failures for ${t}" $?
  line="$(record_pg_users "${t}")"
  [[ "${line}" == "0 "* ]]
  check "bootstrap 13" "no user row" $? "${line}"
  note "## bootstrap 56: before provisioning, spec.admin may change"
  expect_allowed "bootstrap 56" "a change of spec.admin.firstName on ${t}, not yet provisioned (dry-run)" \
    "k patch tenant ${t} --type=merge --dry-run=server -p '{\"spec\":{\"admin\":{\"firstName\":\"E2eRenamed\"}}}'"
  note "## bootstrap 17, first point: restart the operator before the provision call"
  restart_operator
  check "bootstrap 17" "the tenant operator pod was replaced while ${t} waits on the smoke check" $?
  sleep 30
  reason_is "${t}" SmokeCheckFailed && tenant_is "${t}" '(.status.adminProvisioned // false)==false'
  check "bootstrap 17" "after the restart ${t} still waits on the smoke check, unprovisioned" $?
  note "## restore --gateway-address; the bootstrap completes"
  gateway_restore
  check "bootstrap 13" "the operator's original arguments are back" $?
  wait_until "${BOOTSTRAP_TIMEOUT}" "invitationSent on ${t}" tenant_is "${t}" '.status.invitationSent==true'
  check "bootstrap 13" "with the check passing, ${t} bootstraps: invitationSent true" $?
  line="$(record_pg_users "${t}")"
  users_row_ok "${line}" pending true false no
  check "bootstrap 17" "${t} ends with one pending admin" $? "${line}"
  wait_until 60 "one message to the admin of ${t}" mail_count_is "${t}" 1
  record_mail_count "bootstrap 17" "${t}" 1 "after the restart before the provision call"
}

# bootstrap 17 (after adminProvisioned, before the invite), 19, 35: Mailpit at 0.
bs_outage() {
  ev_open 77-mail-outage.txt "Mailpit scaled to 0: the invite fails and retries, then exactly one email (bootstrap 17, 19, 35)"
  local t="${B_OUT}" line v id
  bs_save_logs "${MAIL_NS}" "${MAIL_POD_SELECTOR}" mailpit
  MAIL_REPLICAS="$(k -n "${MAIL_NS}" get deploy "${MAIL_DEPLOY}" -o jsonpath='{.spec.replicas}')"
  MAIL_SCALED_DOWN=1
  mail_scale 0
  wait_until 120 "the Mailpit pods to go" bash -c "[[ -z \"\$(kubectl --context ${CONTEXT} -n ${MAIL_NS} get pods -l ${MAIL_POD_SELECTOR} -o name)\" ]]"
  mailpit_pf_stop
  bs_create "bootstrap 35" "${t}" free "${BS_MIN_FEATURES}"
  wait_until "${READY_TIMEOUT}" "AdminProvisioned InvitationFailed on ${t}" reason_is "${t}" InvitationFailed
  bs_check "bootstrap 35" "AdminProvisioned True, reason InvitationFailed" $?
  bs_status "${t}"
  tenant_is "${t}" '.status.adminProvisioned==true and (.status.invitationSent // false)==false'
  check "bootstrap 35" "adminProvisioned true, invitationSent still false" $?
  [[ "$(cond "${t}" AdminProvisioned message)" =~ smtp_unavailable|502 ]]
  check "bootstrap 35" "the message names the failure (smtp_unavailable or 502)" $?
  tenant_is "${t}" '.status.phase=="Ready" and ([.status.conditions[]?|select(.type=="TenantReady" and .status=="True")]|length==1)'
  check "bootstrap 19" "during the failing invite ${t} stays Ready with TenantReady True" $?
  # notification may answer 502 only after the operator's hook budget, so the series can appear after the
  # failure is on the Tenant: we poll Prometheus for up to 90s (three scrape intervals).
  wait_until 90 "a 502 on POST ${HOOK_INVITE_PATH} from ${t} in Prometheus" invite_502_seen "${t}"
  v="$(prom_increase "${BS_T0}" "$(http_sel "${t}" POST "${HOOK_INVITE_PATH}" 502)")"
  counter_rose 0 "${v}" 1
  check "bootstrap 35" "notification answered POST ${HOOK_INVITE_PATH} with 502 (+${v} in the run, every pod)" $?
  note "## bootstrap 17, second point: restart the operator after adminProvisioned, before a successful invite"
  restart_operator
  check "bootstrap 17" "the tenant operator pod was replaced" $?
  sleep 30
  reason_is "${t}" InvitationFailed && tenant_is "${t}" '.status.adminProvisioned==true and (.status.invitationSent // false)==false'
  check "bootstrap 17" "${t} is still provisioned and not invited" $?
  line="$(record_pg_users "${t}")"
  users_row_ok "${line}" pending true false no
  check "bootstrap 17" "still one pending admin" $? "${line}"
  note "## Mailpit back"
  mail_scale "${MAIL_REPLICAS}"
  cmd "k -n ${MAIL_NS} rollout status deploy/${MAIL_DEPLOY} --timeout=180s"
  MAIL_SCALED_DOWN=0
  mailpit_pf_start
  wait_until "${BOOTSTRAP_TIMEOUT}" "invitationSent on ${t}" tenant_is "${t}" '.status.invitationSent==true'
  check "bootstrap 35" "the retried invite succeeds: invitationSent true, reason $(cond "${t}" AdminProvisioned reason)" $?
  wait_until 60 "one message to the admin of ${t}" mail_count_is "${t}" 1
  sleep 30
  record_mail_count "bootstrap 35" "${t}" 1 "30s after the invite succeeded"
  id="$(mail_ids "$(bs_admin_email "${t}")" | head -1)"
  [[ -n "${id}" ]] && read_welcome "${t}" "${id}"
  bs_check "bootstrap 30" "${t}: the message after the outage has the right content" $? "faults: ${WELCOME_FAULTS}"
}

# bootstrap 34: the resend annotation on kilo (still pending), then on the active admin.
bs_resend() {
  ev_open 78-resend.txt "Resend: a new token and one new email, the old token refused; nothing on an active admin (bootstrap 34)"
  local t="${B_SUB}" id_a id_b gen0 tok_a pw="${TMP}/pw-${B_SUB}" out ev
  RESEND_V1="r1-${BS_RUN_ID}" RESEND_V2="r2-${BS_RUN_ID}"
  id_a="$(mail_ids "$(bs_admin_email "${t}")" | head -1)"
  tok_a="${BS_TOK[${t}]}"
  gen0="$(tenant_gen "${t}")"
  cmd "k annotate tenant ${t} ${RESEND_ANNOTATION}=${RESEND_V1} --overwrite"
  wait_until 180 "inviteResendHandled ${RESEND_V1} and invitationSent on ${t}" tenant_is "${t}" ".status.inviteResendHandled==\"${RESEND_V1}\" and .status.invitationSent==true"
  check "bootstrap 34" "inviteResendHandled ${RESEND_V1}, invitationSent true again" $?
  bs_status "${t}"
  wait_until 60 "a second message to the admin of ${t}" mail_count_is "${t}" 2
  record_mail_count "bootstrap 34" "${t}" 2 "(the first email and exactly one resend)"
  id_b="$(mail_ids "$(bs_admin_email "${t}")" | grep -vxF "${id_a}" | head -1)"
  read_welcome "${t}" "${id_b}"
  bs_check "bootstrap 34" "the new message has the right content" $? "faults: ${WELCOME_FAULTS}"
  [[ "$(cat "${BS_TOK[${t}]}")" != "$(cat "${tok_a}")" ]]
  bs_check "bootstrap 34" "it carries a new token ($(tok_show "$(cat "${tok_a}")") -> $(tok_show "$(cat "${BS_TOK[${t}]}")"))" $?
  bs_password "${pw}"
  setup_post "${t}" "${tok_a}" "${pw}"
  [[ "${SP_CODE} ${SP_BODY}" == '400 {"error":"invalid_token"}' ]]
  bs_check "bootstrap 34" "the old token is refused: 400 invalid_token" $? "${SP_CODE} ${SP_BODY}"
  setup_get "${t}" "${BS_TOK[${t}]}"
  [[ "${SG_CODE}" == 200 ]] && setup_headers_ok "${TMP}/sg.h" "${BS_TOK[${t}]}"
  bs_check "bootstrap 27" "${t}: GET on the new link: 200 with the bootstrap 27 headers" $? "${SG_CODE}; ${HDR_FAULTS}"
  setup_post "${t}" "${BS_TOK[${t}]}" "${pw}"
  [[ "${SP_CODE} ${SP_BODY}" == '200 {"state":"active"}' ]]
  bs_check "bootstrap 34" "the new token is accepted: 200 {\"state\":\"active\"}" $? "${SP_CODE} ${SP_BODY}"
  wait_until "${ACTIVATION_SECONDS}" "adminActivated on ${t}" tenant_is "${t}" '.status.adminActivated==true'
  check "bootstrap 26" "${t}: adminActivated true within ${ACTIVATION_SECONDS}s" $?

  note "## the same value again does nothing"
  cmd "k annotate tenant ${t} ${RESEND_ANNOTATION}=${RESEND_V1} --overwrite"
  touch_tenant "${t}" label "${BS_RUN_ID}-resend-same" >/dev/null
  sleep "${RECONCILE_SETTLE}"
  record_mail_count "bootstrap 34" "${t}" 2 "after re-applying ${RESEND_V1}"

  note "## a new value on the active admin: recorded, ResendIgnored, nothing sent"
  cmd "k annotate tenant ${t} ${RESEND_ANNOTATION}=${RESEND_V2} --overwrite"
  wait_until 120 "inviteResendHandled ${RESEND_V2} on ${t}" tenant_is "${t}" ".status.inviteResendHandled==\"${RESEND_V2}\""
  check "bootstrap 34" "inviteResendHandled ${RESEND_V2} on the active admin" $?
  printf '$ %s\n' "k get events -A -o json | jq '[.items[]|select(.involvedObject.kind==\"Tenant\" and .involvedObject.name==\"${t}\")|{reason,type,count,message}]'" >>"${EV}"
  ev="$(tenant_events "${t}")"
  jq -c '.[]' <<<"${ev}" | bs_redact | tee -a "${EV}" >/dev/null
  jq -e '[.[]|select(.reason=="ResendIgnored")]|length>=1' <<<"${ev}" >/dev/null
  check "bootstrap 34" "a ResendIgnored event on ${t}" $?
  sleep "${RECONCILE_SETTLE}"
  record_mail_count "bootstrap 34" "${t}" 2 "after ${RESEND_V2} on the active admin"
  out="$(tenant_json "${t}" | jq -c --arg a "${RESEND_ANNOTATION}" --arg g "${gen0}" '{generation: .metadata.generation, gen0: ($g|tonumber), annotation: .metadata.annotations[$a],
    operatorMainWrites: [.metadata.managedFields[]?|select((.manager|test("tlm-tenant-operator")) and ((.subresource // "")==""))|.manager]}')"
  note "  ${out}"
  jq -e --arg v "${RESEND_V2}" '.generation==.gen0 and .annotation==$v and (.operatorMainWrites|length==0)' <<<"${out}" >/dev/null
  check "bootstrap 34" "TLM never changed the Tenant's spec or metadata: generation unchanged, our annotation kept, no operator field manager outside status" $?
  note "  The single status write of the reissue (invitationSent false with inviteResendHandled) is judged in 86-status-timeline.txt."
}

# bootstrap 33, 41 (absent): golf, where no invite hook applies.
bs_noinvite() {
  ev_open 79-no-invite-hook.txt "No invite hook: the admin is created, the link waits in ${INVITE_SECRET} for hand delivery (bootstrap 33, 41)"
  local t="${B_NOINV}" ns="tenant-${B_NOINV}" line j url tok ev v
  bs_status "${t}"
  tenant_is "${t}" '.status.adminProvisioned==true and (.status.invitationSent // false)==false and
    ([.status.conditions[]?|select(.type=="AdminProvisioned" and .status=="True" and .reason=="InvitationNotSent")]|length==1)'
  check "bootstrap 33" "adminProvisioned true, invitationSent false, AdminProvisioned True/InvitationNotSent" $?
  line="$(record_pg_users "${t}")"
  users_row_ok "${line}" pending true false no
  check "bootstrap 33" "the admin exists, pending" $? "${line}"
  printf '$ %s\n' "k -n ${ns} get secret ${INVITE_SECRET} -o json | jq -c '{keys: (.data|keys), ownerReferences}'   # keys only" >>"${EV}"
  j="$(k -n "${ns}" get secret "${INVITE_SECRET}" -o json 2>/dev/null)"
  jq -c '{keys: (.data // {}|keys), ownerReferences: [.metadata.ownerReferences[]?|{kind,name,controller}]}' <<<"${j}" | tee -a "${EV}" >/dev/null
  jq -e --arg k "${INVITE_KEY}" --arg t "${t}" '(.data|has($k)) and ([.metadata.ownerReferences[]?|select(.kind=="Tenant" and .name==$t)]|length==1)' <<<"${j}" >/dev/null 2>&1
  check "bootstrap 33" "${INVITE_SECRET} holds ${INVITE_KEY} and is owned by Tenant ${t}" $?
  url="$(jq -r --arg k "${INVITE_KEY}" '.data[$k] // ""' <<<"${j}" | base64 -d 2>/dev/null)"
  j=""
  tok="$(token_from_link "${url}")"
  bs_remember token "${tok}"
  [[ "$(link_from_text "${t}.${ROOT_DOMAIN}" "${SETUP_PATH}" <<<"${url}")" == "${url}" && "$(link_form "${url}")" == "${LINK_FORM}" ]] && token_ok "${tok}"
  bs_check "bootstrap 33" "${INVITE_KEY} is a setup link for https://${t}.${ROOT_DOMAIN}${SETUP_PATH} (token $(tok_show "${tok}"))" $?
  url="" tok=""
  printf '$ %s\n' "k get events -A -o json | jq '[.items[]|select(.involvedObject.kind==\"Tenant\" and .involvedObject.name==\"${t}\")|{reason,type,count,message}]'" >>"${EV}"
  ev="$(tenant_events "${t}")"
  jq -c '.[]' <<<"${ev}" | bs_redact | tee -a "${EV}" >/dev/null
  jq -e --arg s "${ns}/${INVITE_SECRET}" '[.[]|select(.reason=="InvitationNotSent")] as $e | ($e|length==1) and ($e[0].message|contains($s)) and
    ($e[0].message|test("token=|https?://")|not)' <<<"${ev}" >/dev/null
  check "bootstrap 33" "one InvitationNotSent event naming ${ns}/${INVITE_SECRET}, with no link or token" $?
  printf '%s\n' "${ev}" >"${TMP}/golf-events.json"
  [[ "$(leak_scan "${TMP}/golf-events.json" | grep -c ' token$')" -eq 0 ]]
  check "bootstrap 33" "no setup token in the Tenant's events" $?
  record_mail_count "bootstrap 33" "${t}" 0 "(no invite hook)"
  scrape_now "${ns}"
  v="$(prom_increase "${BS_T0}" "$(http_sel "${t}" POST "${HOOK_INVITE_PATH}")")"
  [[ "${v}" == 0 ]]
  check "bootstrap 33" "no POST ${HOOK_INVITE_PATH} call for ${t} in the run, over every pod" $? "+${v}"
  cmd "k -n ${ns} get networkpolicy"
  ! k -n "${ns}" get networkpolicy "${EGRESS_NP}" >/dev/null 2>&1 && \
    k get extendednamespace "${t}" -o json | jq -e '(.spec.mailEgress // [])|length==0' >/dev/null
  check "bootstrap 41" "no ${EGRESS_NP} in ${ns}, and the ExtendedNamespace's mailEgress is empty" $?
}

# bootstrap 41 to 45: the egress and ingress policies, and the probes.
bs_netpol() {
  ev_open 80-network-policies.txt "allow-egress-platform-mail and allow-from-tenant-operator: shape, idempotency, probes (bootstrap 41 to 45)"
  local t="${B_FREE}" ns="tenant-${B_FREE}" ens svcs np rv0 rv1 uid0 uid1 img c svc sa name out want mp_ip
  ens="$(k get extendednamespace "${t}" -o json)"
  printf '$ %s\n' "k get extendednamespace ${t} -o json | jq -c '{mailEgress: .spec.mailEgress, operatorAccess: .spec.operatorAccess}'" >>"${EV}"
  jq -c '{mailEgress: .spec.mailEgress, operatorAccess: .spec.operatorAccess}' <<<"${ens}" | tee -a "${EV}" >/dev/null
  svcs="$(printf '%s\n' "${MAIL_BPS[@]}" | jq -R . | jq -sc .)"
  jq -e --argjson s "${svcs}" '(.spec.mailEgress|sort)==($s|sort)' <<<"${ens}" >/dev/null
  check "bootstrap 41" "the ExtendedNamespace's mailEgress is the blueprints with platformEgress: [mail] (${MAIL_BPS[*]})" $?
  bs_cmd "k -n ${ns} get networkpolicy ${EGRESS_NP} -o json | jq -c '{name: .metadata.name, resourceVersion: .metadata.resourceVersion, spec}'"
  np="$(k -n "${ns}" get networkpolicy "${EGRESS_NP}" -o json 2>/dev/null)"
  jq -e --arg label "${SVC_LABEL}" --argjson svcs "${svcs}" --arg mailns "${MAIL_NS}" --arg port "${MAIL_SMTP_PORT}" "${JQ_EGRESS_NP}" <<<"${np}" >/dev/null
  check "bootstrap 41" "${EGRESS_NP}: pods with ${SVC_LABEL} In (${MAIL_BPS[*]}), egress only TCP ${MAIL_SMTP_PORT} to the Mailpit pods in ${MAIL_NS}" $?
  rv0="$(jq -r .metadata.resourceVersion <<<"${np}")" uid0="$(jq -r .metadata.uid <<<"${np}")"
  touch_tenant "${t}" label "${BS_RUN_ID}-np1" >/dev/null
  touch_tenant "${t}" label "${BS_RUN_ID}-np2" >/dev/null
  sleep "${RECONCILE_SETTLE}"
  rv1="$(k -n "${ns}" get networkpolicy "${EGRESS_NP}" -o jsonpath='{.metadata.resourceVersion}')"
  [[ -n "${rv0}" && "${rv0}" == "${rv1}" ]]
  check "bootstrap 41" "its resourceVersion stays ${rv0} across two reconciles" $? "${rv1}"
  cmd "k -n ${ns} delete networkpolicy ${EGRESS_NP}"
  wait_until 60 "${EGRESS_NP} back" bash -c "kubectl --context ${CONTEXT} -n ${ns} get networkpolicy ${EGRESS_NP} >/dev/null 2>&1" || {
    touch_tenant "${t}" label "${BS_RUN_ID}-np3" >/dev/null
    wait_until 60 "${EGRESS_NP} back after a reconcile" bash -c "kubectl --context ${CONTEXT} -n ${ns} get networkpolicy ${EGRESS_NP} >/dev/null 2>&1"
  }
  uid1="$(k -n "${ns}" get networkpolicy "${EGRESS_NP}" -o jsonpath='{.metadata.uid}' 2>/dev/null)"
  [[ -n "${uid1}" && "${uid1}" != "${uid0}" ]]
  check "bootstrap 41" "${EGRESS_NP} comes back after a delete (new uid)" $?

  note "## bootstrap 45: ${OPACCESS_NP} and the RoleBinding"
  bs_cmd "k -n ${ns} get networkpolicy ${OPACCESS_NP} -o json | jq -c '{name: .metadata.name, resourceVersion: .metadata.resourceVersion, spec}'"
  np="$(k -n "${ns}" get networkpolicy "${OPACCESS_NP}" -o json 2>/dev/null)"
  jq -e --arg label "${SVC_LABEL}" --argjson svcs "$(jq -c '[.spec.operatorAccess[].service]' <<<"${ens}")" \
    --argjson ports "$(jq -c '[.spec.operatorAccess[].ports[]]' <<<"${ens}")" "${JQ_OPACCESS_NP}" <<<"${np}" >/dev/null
  check "bootstrap 45" "${OPACCESS_NP}: only the tenant operator's pods in tlm-system, only the hook ports, only to the operatorAccess services" $?
  jq -e '[.spec.operatorAccess[].service]|sort==["auth","notification"]' <<<"${ens}" >/dev/null
  check "bootstrap 45" "operatorAccess names the hook blueprints, auth and notification" $?
  bs_cmd "k -n ${ns} get rolebinding ${OP_ROLEBINDING} -o json | jq -c '{roleRef, subjects}'"
  k -n "${ns}" get rolebinding "${OP_ROLEBINDING}" -o json | jq -e --arg role "${SECRETS_ROLE}" "${JQ_ROLEBINDING}" >/dev/null
  check "bootstrap 48" "RoleBinding ${OP_ROLEBINDING} binds ClusterRole ${SECRETS_ROLE} to tlm-system/tlm-tenant-operator only" $?

  note "## bootstrap 42 to 45: probe pods. SMTP_PY and PROBE_PY (tcp) from pods built on the notification image, in ${ns}:"
  note "${SMTP_PY}"
  img="$(k -n "${ns}" get deploy "${HOOK_INVITE_BP}" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  mp_ip="$(k -n "${MAIL_NS}" get pods -l "${MAIL_POD_SELECTOR}" -o jsonpath='{.items[0].status.podIP}')"
  note "  image ${img}; Mailpit pod IP ${mp_ip:-?}"
  note "  Every connect gets ${PROBE_CONNECT_S}s. A timeout counts as blocked only next to a positive control from a pod of"
  note "  the same kind started at the same time: the notification-labelled pod reaching SMTP here, and an operator-labelled"
  note "  (never Ready) pod in ${OP_NS} below. Calico takes a few seconds to add a new pod's address to the far side's rules."
  local cases=("notification notification" "auth auth" "workspace workspace" "messaging messaging" "- -") ready=() ctl=1 ctl_pod="e2e-mp-notification"
  for c in "${cases[@]}"; do
    read -r svc sa <<<"${c}"
    probe_pod_create "${ns}" "e2e-mp-${svc/#-/nolabel}" "${img}" "${svc}" "${sa}"
  done
  for c in "${cases[@]}"; do
    read -r svc sa <<<"${c}"
    name="e2e-mp-${svc/#-/nolabel}"
    if probe_pod_wait "${ns}" "${name}"; then ready+=("${c}"); else check "bootstrap 43" "probe pod ${name} Ready" 1; fi
  done
  note "## positive control: ${ctl_pod} (${SVC_LABEL}=notification) reaches SMTP ${MAIL_HOST}:${MAIL_SMTP_PORT}"
  printf '$ %s\n' "k -n ${ns} exec ${ctl_pod} -- python3 -c \"\$SMTP_PY\" ${MAIL_HOST} ${MAIL_SMTP_PORT} ${PROBE_CONNECT_S}   # retried while Calico catches up" >>"${EV}"
  wait_until 90 "${ctl_pod} to complete an SMTP EHLO" smtp_ok "${ns}" "${ctl_pod}"
  ctl=$?
  check "bootstrap 42" "${SVC_LABEL}=notification: SMTP EHLO to ${MAIL_HOST}:${MAIL_SMTP_PORT} succeeds (also the positive control for the timeouts below)" "${ctl}"
  for c in "${ready[@]}"; do
    read -r svc sa <<<"${c}"
    name="e2e-mp-${svc/#-/nolabel}"
    if [[ "${svc}" != notification ]]; then
      out="$(cmd "k -n ${ns} exec ${name} -- python3 -c \"\$SMTP_PY\" ${MAIL_HOST} ${MAIL_SMTP_PORT} ${PROBE_CONNECT_S}")"
      blocked_ok "${out##*$'\n'}" "${ctl}"
      check "bootstrap 43" "${SVC_LABEL}=${svc/#-/<none>}: SMTP to ${MAIL_HOST}:${MAIL_SMTP_PORT} times out after ${PROBE_CONNECT_S}s, next to the passing control" $? \
        "${out##*$'\n'}; control $([[ ${ctl} -eq 0 ]] && echo passed || echo failed)"
    fi
    out="$(cmd "k -n ${ns} exec ${name} -- python3 -c \"\$PROBE_PY\" ${MAIL_HOST} ${MAIL_UI_PORT} tcp ${PROBE_CONNECT_S}")"
    blocked_ok "${out}" "${ctl}"
    check "bootstrap 44" "${SVC_LABEL}=${svc/#-/<none>}: TCP to the Mailpit UI ${MAIL_UI_PORT} times out, next to the passing control" $? \
      "${out##*$'\n'}; control $([[ ${ctl} -eq 0 ]] && echo passed || echo failed)"
    if [[ -n "${mp_ip}" ]]; then
      out="$(cmd "k -n ${ns} exec ${name} -- python3 -c \"\$PROBE_PY\" ${mp_ip} ${MAIL_UI_PORT} tcp ${PROBE_CONNECT_S}")"
      blocked_ok "${out}" "${ctl}"
      check "bootstrap 44" "${SVC_LABEL}=${svc/#-/<none>}: TCP to the Mailpit pod IP on ${MAIL_UI_PORT} times out, next to the passing control" $? "${out##*$'\n'}"
    fi
    if [[ "${svc}" == notification ]]; then
      local target
      for target in "${HOOK_PROVISION_BP}.tenant-${B_SUB}.svc.cluster.local ${HOOK_PORT}" "kubernetes.default.svc.cluster.local 443" \
        $(k -n platform-pki get svc -o json 2>/dev/null | jq -r '.items[]|"\(.metadata.name).platform-pki.svc.cluster.local:\(.spec.ports[0].port)"'); do
        target="${target/:/ }"
        out="$(cmd "k -n ${ns} exec ${name} -- python3 -c \"\$PROBE_PY\" ${target} tcp ${PROBE_CONNECT_S}")"
        blocked_ok "${out}" "${ctl}"
        check "bootstrap 45" "from the notification-labelled pod: ${target/ /:} times out, while the same pod reaches SMTP" $? "${out##*$'\n'}"
      done
    fi
  done
  for c in "${cases[@]}"; do read -r svc sa <<<"${c}"; probe_pod_delete "${ns}" "e2e-mp-${svc/#-/nolabel}"; done

  note "## bootstrap 45: a pod in ${OP_NS} without ${OP_SELECTOR} can't reach ${HOOK_PROVISION_BP}:${HOOK_PORT}; an operator-labelled pod started with it can"
  local hook="${HOOK_PROVISION_BP}.${ns}.svc.cluster.local" opctl=1
  probe_pod_create "${OP_NS}" e2e-mp-tlm-system "${img}" - -
  probe_pod_create "${OP_NS}" e2e-mp-tlm-system-ctl "${img}" - - operator
  if probe_pod_wait "${OP_NS}" e2e-mp-tlm-system && probe_pod_wait "${OP_NS}" e2e-mp-tlm-system-ctl operator; then
    printf '$ %s\n' "k -n ${OP_NS} exec e2e-mp-tlm-system-ctl -- python3 -c \"\$PROBE_PY\" ${hook} ${HOOK_PORT} tcp ${PROBE_CONNECT_S}   # retried while Calico catches up" >>"${EV}"
    wait_until 90 "the operator-labelled control to connect to ${HOOK_PROVISION_BP}:${HOOK_PORT}" tcp_ok "${OP_NS}" e2e-mp-tlm-system-ctl "${hook}" "${HOOK_PORT}"
    opctl=$?
    check "bootstrap 45" "positive control: a ${OP_SELECTOR} pod in ${OP_NS} (never Ready, so outside the operator's Services) connects to ${HOOK_PROVISION_BP}.${ns}:${HOOK_PORT}" "${opctl}"
    out="$(cmd "k -n ${OP_NS} exec e2e-mp-tlm-system -- python3 -c \"\$PROBE_PY\" ${hook} ${HOOK_PORT} tcp ${PROBE_CONNECT_S}")"
    blocked_ok "${out}" "${opctl}"
    check "bootstrap 45" "${OP_NS} pod without ${OP_SELECTOR}: ${HOOK_PROVISION_BP}.${ns}:${HOOK_PORT} times out, next to the passing control" $? "${out##*$'\n'}"
  else
    check "bootstrap 45" "probe pods in ${OP_NS} running" 1
  fi
  # The control carries the operator's pod label, so it must be gone before anything selects operator pods again.
  cmd "k -n ${OP_NS} delete pod e2e-mp-tlm-system e2e-mp-tlm-system-ctl --grace-period=0 --wait=true --ignore-not-found"
  note "  The allowed path itself is proven by every bootstrap in this run: the operator's calls reach the hooks."
  note "  The isolation group (46-isolation.txt) ran earlier in this run, with these policies in place."

  note "## bootstrap 41: the policy goes when mailEgress becomes empty (${B_OUT}: notification disabled after its email)"
  cmd "k patch tenant ${B_OUT} --type=merge -p '{\"spec\":{\"features\":{\"${HOOK_INVITE_BP}\":{\"enabled\":false}}}}'"
  wait_until 180 "${EGRESS_NP} removed from tenant-${B_OUT}" bash -c "! kubectl --context ${CONTEXT} -n tenant-${B_OUT} get networkpolicy ${EGRESS_NP} >/dev/null 2>&1"
  check "bootstrap 41" "${EGRESS_NP} is deleted from tenant-${B_OUT} once its mailEgress is empty" $?
  k get extendednamespace "${B_OUT}" -o json | jq -e '(.spec.mailEgress // [])|length==0' >/dev/null
  check "bootstrap 41" "the ExtendedNamespace of ${B_OUT} has no mailEgress" $?
}

# The operator's client identity is its DNS SAN in tlm-system; a tenant service's own platform-ca cert, whose SAN is
# its blueprint name, is refused by the internal hooks.
bs_client_identity() {
  ev_open 88-client-identity.txt "Client identity: ${OP_CLIENT_ID} only; a tenant service's own cert gets 403 forbidden_client (bootstrap 45)"
  local ns="tenant-${B_FREE}" bp path out v c
  bs_cmd "k -n ${OP_NS} get certificate ${OP_CLIENT_CERT} -o jsonpath='{.spec.dnsNames}{\" \"}{.spec.usages}'"
  k -n "${OP_NS}" get certificate "${OP_CLIENT_CERT}" -o json 2>/dev/null |
    jq -e --arg id "${OP_CLIENT_ID}" '.spec.dnsNames[0]==$id and (.spec.dnsNames|index("tlm-tenant-operator")|not) and (.spec.usages|index("client auth"))' >/dev/null
  check "bootstrap 45" "the operator's client certificate's first DNS SAN is ${OP_CLIENT_ID}, without the bare name tlm-tenant-operator" $?
  for bp in "${HOOK_PROVISION_BP}" "${HOOK_INVITE_BP}"; do
    printf '$ %s\n' "k -n ${ns} get deploy ${bp} -o json | jq -r '<env INTERNAL_CLIENTS>'" >>"${EV}"
    v="$(k -n "${ns}" get deploy "${bp}" -o json 2>/dev/null | jq -r '[.spec.template.spec.containers[].env[]?|select(.name=="INTERNAL_CLIENTS")|.value][0] // ""')"
    note "  ${v}"
    [[ "${v}" == "${OP_CLIENT_ID}" ]]
    check "bootstrap 45" "${bp} admits only ${OP_CLIENT_ID} as an internal client" $? "INTERNAL_CLIENTS=${v}"
  done
  bs_cmd "k -n ${ns} get certificate ${CLIENT_CERT_BP} -o jsonpath='{.spec.secretName} {.spec.dnsNames[0]} {.spec.issuerRef.name} {.spec.usages}'"
  c="$(k -n "${ns}" get certificate "${CLIENT_CERT_BP}" -o json 2>/dev/null)"
  jq -e --arg b "${CLIENT_CERT_BP}" '.spec.secretName==($b+"-tls") and .spec.dnsNames[0]==$b and .spec.issuerRef.name=="platform-ca" and (.spec.usages|index("client auth"))' <<<"${c}" >/dev/null
  check "bootstrap 45" "${CLIENT_CERT_BP}-tls is a platform-ca client-auth cert whose SAN is the blueprint name ${CLIENT_CERT_BP}" $?
  for c in "${HOOK_PROVISION_BP} ${HOOK_PROVISION_PATH}" "${HOOK_INVITE_BP} ${HOOK_INVITE_PATH}"; do
    read -r bp path <<<"${c}"
    out="$(cmd "k -n ${ns} exec deploy/${CLIENT_CERT_BP} -- python3 -c \"\$CLIENT_PY\" ${bp}.${ns}.svc.cluster.local ${HOOK_PORT} ${path} ${SVC_TLS_DIR}/tls.crt ${SVC_TLS_DIR}/tls.key ${PROBE_CONNECT_S}")"
    forbidden_ok "${out##*$'\n'}"
    check "bootstrap 45" "${CLIENT_CERT_BP}'s own cert on POST ${bp}${path}: 403 forbidden_client" $? \
      "${out##*$'\n'}$([[ "${out}" == *TCP_TIMEOUT* ]] && echo ': a NetworkPolicy blocked it first, so the identity check was not reached')"
  done
}

# bootstrap 56, 57: the webhook rules, through the webhook and with it removed.
bs_freeze() {
  ev_open 81-webhook-rules.txt "Webhook rules: spec.admin frozen after provisioning, setupPath an Exact ingress path (bootstrap 56, 57)"
  local t="${B_FREE}" f
  note "## bootstrap 56: ${t} is provisioned (adminProvisioned true); every spec.admin field is frozen"
  local cel by=tenant rule=T-admin-frozen msg="${M_FROZEN}"
  printf '$ %s\n' "k get crd tenants.tlm.quantaspace.com -o json | jq -r \"\${JQ_ADMIN_CEL_MSG}\"" >>"${EV}"
  cel="$(k get crd tenants.tlm.quantaspace.com -o json 2>/dev/null | jq -r "${JQ_ADMIN_CEL_MSG}")"
  note "  ${cel:-none}"
  [[ -n "${cel}" ]]
  check "bootstrap 56" "the Tenant CRD has a CEL transition rule (oldSelf) for spec.admin" $?
  if [[ -n "${cel}" ]]; then
    # The API server runs the schema, CEL included, before the validating webhooks, so CEL now refuses first.
    by=schema rule=- msg="${cel}"
    note "  CEL runs before the webhook, so every refusal below is the schema's, with the CEL message"
  fi
  deny_update "bootstrap 56" "${by}" "${rule}" "firstName, on a merge patch of ${t}" tenants "${t}" '.spec.admin.firstName="E2eRenamed"' \
    "k patch tenant ${t} --type=merge --dry-run=server -p '{\"spec\":{\"admin\":{\"firstName\":\"E2eRenamed\"}}}'" "${msg}"
  f="$(next_doc)-ssa.json"
  doc "${f}" "$(jq -c '.spec.admin.lastName="E2eRenamed"' <<<"${BS_DOC[${t}]}" | jq -c '.spec.plan="subscription"')"
  deny_update "bootstrap 56" "${by}" "${rule}" "lastName, on a server-side apply of ${t}" tenants "${t}" '.spec.admin.lastName="E2eRenamed"' \
    "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f \$M/${f}" "${msg}"
  f="$(next_doc)-apply.json"
  doc "${f}" "$(jq -c --arg e "renamed-${BS_RUN_ID}@example.com" '.spec.admin.email=$e|.spec.plan="subscription"' <<<"${BS_DOC[${t}]}")"
  deny_update "bootstrap 56" "${by}" "${rule}" "email, on kubectl apply of ${t}" tenants "${t}" ".spec.admin.email=\"renamed-${BS_RUN_ID}@example.com\"" \
    "k apply --dry-run=server -f \$M/${f}" "${msg}"
  if [[ -n "${cel}" ]]; then
    note "## bootstrap 56: a path the webhook doesn't see: the validating webhook configuration removed, CEL alone refuses"
    if remove_webhook; then
      deny_update "bootstrap 56" schema - "firstName with no webhook registered" tenants "${t}" '.spec.admin.firstName="E2eNoWebhook"' \
        "k patch tenant ${t} --type=merge --dry-run=server -p '{\"spec\":{\"admin\":{\"firstName\":\"E2eNoWebhook\"}}}'" "${cel}"
      restore_webhook
      check "bootstrap 56" "the validating webhook configuration is back" $?
    else
      check "bootstrap 56" "removed the webhook configuration for the CEL-only case" 1
    fi
  fi
  note "  The same change before provisioning is accepted: 76-smoke-check.txt (${B_SMOKE})."

  note "## bootstrap 57: provisionAdmin.setupPath must be one of the blueprint's Exact ingress paths"
  local hook='"path":"/hook/provision","servicePort":8443'
  f="$(next_doc).json"; doc "${f}" "$(bp_merge e2e-onboarding "{\"spec\":{\"ingress\":[{\"path\":\"/start\",\"pathType\":\"Exact\",\"servicePort\":8443}],\"onboarding\":{\"provisionAdmin\":{${hook},\"setupPath\":\"/elsewhere\"}}}}")"
  deny_create "bootstrap 57" blueprint B-onboarding-setup-path "setupPath /elsewhere, not an ingress path" serviceblueprints "${f}" "$(m_setup_path /elsewhere)"
  f="$(next_doc).json"; doc "${f}" "$(bp_merge e2e-onboarding "{\"spec\":{\"ingress\":[{\"path\":\"/start\",\"pathType\":\"PathPrefix\",\"servicePort\":8443}],\"onboarding\":{\"provisionAdmin\":{${hook},\"setupPath\":\"/start\"}}}}")"
  deny_create "bootstrap 57" blueprint B-onboarding-setup-path "setupPath /start on a PathPrefix rule" serviceblueprints "${f}" "$(m_setup_path /start)"
  f="$(next_doc).json"; doc "${f}" "$(bp_merge e2e-onboarding "{\"spec\":{\"ingress\":[{\"path\":\"/start\",\"pathType\":\"Exact\",\"servicePort\":8443}],\"onboarding\":{\"provisionAdmin\":{${hook},\"setupPath\":\"/start\"}}}}")"
  expect_allowed "bootstrap 57" "setupPath /start on an Exact /start rule" "k create --dry-run=server -f \$M/${f}"
  expect_allowed "bootstrap 57" "the nexus auth blueprint (dry-run server-side apply of the shipped file)" \
    "k apply --server-side --field-manager=tlm-e2e --dry-run=server -f ${NEXUS_DIR}/blueprints/${HOOK_PROVISION_BP}.yaml"
  f="$(next_doc).json"; doc "${f}" "$(bp_merge e2e-onboarding "{\"spec\":{\"ingress\":[{\"path\":\"/start\",\"pathType\":\"Exact\",\"servicePort\":8443}],\"onboarding\":{\"provisionAdmin\":{${hook},\"setupPath\":\"/start\",\"fields\":{\"email\":\"x\"}}}}}")"
  deny_create "bootstrap 57" schema - "fields overriding email" serviceblueprints "${f}" "${M_FIELDS}"
  f="$(next_doc).json"; doc "${f}" "$(bp_merge e2e-onboarding '{"spec":{"generatedSecrets":[{"name":"tlm-e2e","key":"K"}]}}')"
  deny_create "bootstrap 57" schema - "a generatedSecrets name starting with tlm-" serviceblueprints "${f}" "${M_TLM_SECRET}"
  f="$(next_doc).json"; doc "${f}" "$(bp_merge e2e-onboarding '{"spec":{"generatedSecrets":[{"name":"e2e-signing-tls","key":"K"}]}}')"
  deny_either "bootstrap 57" "a generatedSecrets name ending in -tls (it would collide with a service cert Secret)" serviceblueprints "${f}" "${M_TLS_SECRET}"

  note "## bootstrap 57: reserved blueprint names: ${RESERVED_NAMES[*]}"
  local n
  for n in "${RESERVED_NAMES[@]}"; do
    f="$(next_doc).json"; doc "${f}" "$(bp_new "${n}")"
    deny_either "bootstrap 57" "blueprint name ${n} (reserved)" serviceblueprints "${f}" "${M_RESERVED}"
  done
  f="$(next_doc).json"; doc "${f}" "$(bp_new e2e-tlmish)"
  expect_allowed "bootstrap 57" "an ordinary blueprint name next to them (e2e-tlmish)" "k create --dry-run=server -f \$M/${f}"
  ens_reserved_check
}

# deny_either <label> <case> <plural> <file under $M> <pattern ...>: a create refused by the blueprint webhook or by the
# schema (CEL), whichever the build has; the Status says which, and the patterns must match its causes either way.
deny_either() {
  local ac="$1" desc="$2" plural="$3" file="$4" by=schema
  shift 4
  api_request POST "${plural}" "${M}/${file}"
  status_by_webhook "${ST}" "${WH_BLUEPRINT}" && by=blueprint
  note "  refused by: ${by}"
  if [[ "${by}" == blueprint ]]; then
    [[ "${ST_RC}" -ne 0 ]] && causes_match "${ST}" loose "$@"
    check "${ac}" "denied by blueprint: ${desc}" $? "$(printf 'exit %s; want causes: %s' "${ST_RC}" "$*")"
  else
    verdict_status "${ac}" schema - "${desc}" "$@"
  fi
  user_view "${ac}" "${desc}" "k apply --dry-run=server -f \$M/${file}" "$(kind_of "${plural}")" "$@"
}

# An ExtendedNamespace listing reserved names as services: it may be refused outright, or accepted with no
# Certificate or Secret issued for them while the ordinary service next to them gets its cert (the positive control).
ens_reserved_check() {
  local name="e2e-ens-${BS_RUN_ID}" ns d r ok n out
  ns="tenant-${name}"
  note "## bootstrap 57: ExtendedNamespace ${name} with services ${CLIENT_CERT_BP} ${RESERVED_NAMES[*]}"
  d="$(ens_reserved_doc "${name}")"
  printf '$ %s\n' "k create -f - <<<'${d}'" >>"${EV}"
  out="$(k create -f - <<<"${d}" 2>&1)"; r=$?
  printf '%s\n' "${out}" | tee -a "${EV}" >/dev/null
  if [[ "${r}" -ne 0 ]]; then
    grep -qE -- "${M_RESERVED#re:}" <<<"${out}"
    check "bootstrap 57" "the ExtendedNamespace with reserved service names is refused at admission (so nothing is issued)" $? "$(head -c 200 <<<"${out}")"
    return 0
  fi
  ENS_RESERVED="${name}" ENS_RESERVED_CREATED=1
  wait_until 180 "Certificate ${CLIENT_CERT_BP} in ${ns}" bash -c "kubectl --context ${CONTEXT} -n ${ns} get certificates.cert-manager.io ${CLIENT_CERT_BP} -o name >/dev/null 2>&1"
  check "bootstrap 57" "positive control: ${CLIENT_CERT_BP} got its Certificate in ${ns}" $?
  sleep "${RECONCILE_SETTLE}"
  cmd "k -n ${ns} get certificates.cert-manager.io,secrets -o name"
  ok=0
  for n in "${RESERVED_NAMES[@]}"; do
    k -n "${ns}" get certificates.cert-manager.io "${n}" >/dev/null 2>&1 && ok=1
    k -n "${ns}" get secret "${n}-tls" >/dev/null 2>&1 && ok=1
  done
  check "bootstrap 57" "no Certificate and no <name>-tls Secret for the reserved services ${RESERVED_NAMES[*]}" "${ok}"
  ens_reserved_delete
}

ens_reserved_delete() {
  [[ "${ENS_RESERVED_CREATED}" -eq 1 ]] || return 0
  k delete extendednamespace "${ENS_RESERVED}" --wait=false >/dev/null 2>&1
  ENS_RESERVED_CREATED=0
}

# bootstrap 48: RBAC.
bs_rbac() {
  ev_open 85-rbac.txt "RBAC: Secrets only inside tenant namespaces, bind on one ClusterRole (bootstrap 48)"
  local ns="tenant-${B_FREE}" v ans sa
  local -a a
  for v in "get secrets -n platform-pki no" "list secrets -n platform-pki no" "get secrets -A no" "list secrets -n ${ns} no" "watch secrets -n ${ns} no" \
    "get secrets -n ${ns} yes" "create secrets -n ${ns} yes" "patch secrets -n ${ns} yes" "delete secrets -n ${ns} yes" "get secrets -n ${OP_NS} no"; do
    read -r -a a <<<"${v}"
    ans="$(cmd "k auth can-i ${a[*]:0:${#a[@]}-1} --as=${OP_SA_USER}")"
    [[ "${ans##*$'\n'}" == "${a[-1]}" ]]
    check "bootstrap 48" "tenant operator: can-i ${a[*]:0:${#a[@]}-1} -> ${a[-1]}" $? "${ans##*$'\n'}"
  done
  for v in "get secrets -n ${ns} no" "get secrets -A no" "bind clusterroles/${SECRETS_ROLE} yes" "bind clusterroles/cluster-admin no" "delete networkpolicies -n ${ns} yes"; do
    read -r -a a <<<"${v}"
    ans="$(cmd "k auth can-i ${a[*]:0:${#a[@]}-1} --as=${ENS_SA_USER}")"
    [[ "${ans##*$'\n'}" == "${a[-1]}" ]]
    check "bootstrap 48" "extended namespace operator: can-i ${a[*]:0:${#a[@]}-1} -> ${a[-1]}" $? "${ans##*$'\n'}"
  done
  bs_cmd "k get clusterrole ${SECRETS_ROLE} -o json | jq -c .rules"
  k get clusterrole "${SECRETS_ROLE}" -o json | jq -e "${JQ_SECRETS_ROLE}" >/dev/null
  check "bootstrap 48" "ClusterRole ${SECRETS_ROLE}: only get, create, patch and delete on secrets" $?
  printf '$ %s\n' "k get rolebindings -A -o json | jq '[.items[]|select(.roleRef.name==\"${SECRETS_ROLE}\")|.metadata.namespace]'; k get clusterrolebindings -o json | jq '[...]'" >>"${EV}"
  v="$(k get rolebindings -A -o json | jq -c --arg r "${SECRETS_ROLE}" '[.items[]|select(.roleRef.kind=="ClusterRole" and .roleRef.name==$r)|.metadata.namespace]')"
  note "  bound in: ${v}"
  jq -e 'length>0 and all(startswith("tenant-"))' <<<"${v}" >/dev/null &&
    [[ "$(k get clusterrolebindings -o json | jq --arg r "${SECRETS_ROLE}" '[.items[]|select(.roleRef.name==$r)]|length')" == 0 ]]
  check "bootstrap 48" "${SECRETS_ROLE} is bound only by RoleBindings in tenant namespaces, never cluster-wide" $?
  note "## no tenant service account can read Secrets"
  for sa in $(k -n "${ns}" get serviceaccounts -o jsonpath='{.items[*].metadata.name}'); do
    if [[ "${sa}" == "${PG_CLUSTER}" ]]; then note "  ${ns}/${sa}: CloudNativePG's instance role, not a tenant service; skipped"; continue; fi
    ans="$(k auth can-i get secrets -n "${ns}" --as="system:serviceaccount:${ns}:${sa}" 2>/dev/null)"
    printf '$ k auth can-i get secrets -n %s --as=system:serviceaccount:%s:%s\n  %s\n' "${ns}" "${ns}" "${sa}" "${ans}" >>"${EV}"
    [[ "${ans}" == no ]]
    check "bootstrap 48" "service account ${ns}/${sa} can't get secrets" $?
  done
}

# bootstrap 49, 50 and the trace half of bootstrap 47.
bs_observability() {
  ev_open 83-observability.txt "Metrics and traces of the bootstrap, with the tenant label; no token in any span (bootstrap 47, 49, 50)"
  local t v s c m step q id trace found f f2 n_traces=0 n_gw=0 n_setup=0 hits=0
  scrape_now "tenant-${B_FREE}" "tenant-${B_SUB}" operator
  note "## bootstrap 49: tlm_onboarding_steps_total{tenant, step, result}"
  printf '$ %s\n' "promq 'sum by (tenant, step, result) (tlm_onboarding_steps_total{tenant=~\"$(IFS='|'; echo "${BS_TENANTS[*]}")\"})'" >>"${EV}"
  promq "sum by (tenant, step, result) (tlm_onboarding_steps_total{tenant=~\"$(IFS='|'; echo "${BS_TENANTS[*]}")\"})" |
    jq -r '.data.result|sort_by(.metric.tenant,.metric.step)[]|"  \(.metric.tenant) \(.metric.step) \(.metric.result) \(.value[1])"' | tee -a "${EV}" >/dev/null
  for c in "${B_FREE} smoke_check success" "${B_FREE} provision success" "${B_FREE} invite success" "${B_FREE} admin_status success" \
    "${B_SUB} provision success" "${B_SUB} invite success" "${B_SMOKE} smoke_check unavailable" "${B_OUT} invite unavailable"; do
    read -r t step s <<<"${c}"
    v="$(prom_increase "${BS_T0}" "tlm_onboarding_steps_total{tenant=\"${t}\",step=\"${step}\",result=\"${s}\"}")"
    counter_rose 0 "${v}" 1
    check "bootstrap 49" "tlm_onboarding_steps_total{tenant=\"${t}\",step=\"${step}\",result=\"${s}\"} rose by ${v} in the run (every operator pod)" $?
  done
  v="$(prom_increase "${BS_T0}" "tlm_onboarding_steps_total{tenant=\"${B_SUB}\",step=~\"resend|reissue\",result=\"success\"}")"
  counter_rose 0 "${v}" 1
  check "bootstrap 49" "the resend on ${B_SUB} is counted (step resend or reissue): +${v}" $?
  local missing=""
  for step in smoke_check provision invite admin_status; do
    v="$(prom_increase "${BS_T0}" "tlm_onboarding_step_duration_seconds_count{step=\"${step}\"}")"
    counter_rose 0 "${v}" 1 || missing+="${step} "
  done
  [[ -z "${missing}" ]]
  check "bootstrap 49" "tlm_onboarding_step_duration_seconds has observations in the run for smoke_check, provision, invite and admin_status" $? "none for: ${missing}"
  note "## bootstrap 49: the app's request counters and latency by route and status, with tenant"
  for c in "${B_FREE} POST ${HOOK_PROVISION_PATH} 201" "${B_FREE} GET ${HOOK_STATUS_PATH} 200" "${B_FREE} GET ${SETUP_PATH} 200" \
    "${B_FREE} POST ${SETUP_PATH} 200" "${B_FREE} POST ${SETUP_PATH} 400" "${B_FREE} POST ${HOOK_INVITE_PATH} 202" "${B_OUT} POST ${HOOK_INVITE_PATH} 502"; do
    read -r t m q s <<<"${c}"
    v="$(prom_increase "${BS_T0}" "$(http_sel "${t}" "${m}" "${q}" "${s}")")"
    counter_rose 0 "${v}" 1
    check "bootstrap 49" "http_requests_total{tenant=\"${t}\",method=\"${m}\",route=\"${q}\",code=\"${s}\"} rose by ${v} in the run (every pod)" $?
    v="$(prom_increase "${BS_T0}" "$(http_sel "${t}" "${m}" "${q}" "" http_request_duration_seconds_count)")"
    counter_rose 0 "${v}" 1
    check "bootstrap 49" "http_request_duration_seconds{tenant=\"${t}\",method=\"${m}\",route=\"${q}\"} has ${v} observations in the run" $?
  done
  for c in "${B_FREE} sent" "${B_SUB} sent" "${B_OUT} failed"; do
    read -r t s <<<"${c}"
    v="$(prom_increase "${BS_T0}" "nexus_notification_emails_total{tenant=\"${t}\",kind=\"welcome\",result=\"${s}\"}")"
    counter_rose 0 "${v}" 1
    check "bootstrap 49" "nexus_notification_emails_total{tenant=\"${t}\",kind=\"welcome\",result=\"${s}\"} rose by ${v} in the run (every pod)" $?
  done
  printf '$ %s\n' "dashboards_ok ${NEXUS_DIR}/deploy/dashboards/nexus-services.json deploy/platform/observability/dashboards/tlm-onboarding.json" >>"${EV}"
  dashboards_ok "${NEXUS_DIR}/deploy/dashboards/nexus-services.json" "${ROOT}/deploy/platform/observability/dashboards/tlm-onboarding.json"
  check "bootstrap 49" "the dashboards have rows for the bootstrap routes, the email counter and tlm_onboarding_*" $?

  note "## bootstrap 50: spans of one bootstrap run (${B_FREE}) in Tempo, with tenant, and their attributes"
  local start end attrs="${TMP}/span-attrs.txt"
  start="$(epoch "${RUN_START_TS}")" end="$(date +%s)"
  : >"${attrs}"
  for s in "POST ${HOOK_PROVISION_PATH}" "POST ${HOOK_INVITE_PATH}" "GET ${SETUP_PATH}" "POST ${SETUP_PATH}" "smtp.send"; do
    q="{ (resource.tenant = \"${B_FREE}\" || span.tenant = \"${B_FREE}\") && name = \"${s}\" }"
    printf '$ %s\n' "tempo 'api/search?q=${q}&limit=20&start=<run start>&end=<now>' then tempo api/traces/<id>" >>"${EV}"
    found=""
    for id in $(tempo "api/search?q=$(jq -rn --arg q "${q}" '$q|@uri')&limit=20&start=${start}&end=${end}" 2>/dev/null | jq -r '.traces[]?.traceID'); do
      trace="$(tempo "api/traces/${id}" 2>/dev/null)" || continue
      found="$(span_with_tenant "${s}" "${B_FREE}" <<<"${trace}")"
      [[ -n "${found}" ]] && break
    done
    printf '%s\n' "${found}" >>"${attrs}"
    bs_note "  ${found:-none}"
    [[ -n "${found}" ]]
    check "bootstrap 50" "Tempo has a \"${s}\" span with tenant=${B_FREE}" $?
  done
  hits="$(leak_scan "${attrs}" | wc -l)"
  [[ "${hits}" -eq 0 ]]
  check "bootstrap 50" "no span attribute above holds an admin email or name, a token, a password or the JWT value" $? "$(leak_scan "${attrs}" | awk '{print $2}' | sort | uniq -c | tr '\n' ' ')"

  note "## bootstrap 47: every trace of ${B_FREE} and ${B_SUB} in the run, the gateway's spans included, searched for each run token"
  f="${TMP}/traces"
  mkdir -p "${f}"
  for t in "${B_FREE}" "${B_SUB}"; do
    q="{ resource.tenant = \"${t}\" }"
    printf '$ %s\n' "tempo 'api/search?q=${q}&limit=200&start=<run start>&end=<now>' then each api/traces/<id> into a private file" >>"${EV}"
    for id in $(tempo "api/search?q=$(jq -rn --arg q "${q}" '$q|@uri')&limit=200&start=${start}&end=${end}" 2>/dev/null | jq -r '.traces[]?.traceID' | sort -u); do
      tempo "api/traces/${id}" >"${f}/${id}.json" 2>/dev/null || continue
      n_traces=$((n_traces + 1))
      jq -e --arg g "${GATEWAY_SVC}" "[${JQ_SPANS}|select(.service|startswith(\$g))]|length>0" "${f}/${id}.json" >/dev/null 2>&1 && n_gw=$((n_gw + 1))
      jq -e --arg p "${SETUP_PATH}" "[${JQ_SPANS}|select(.name|endswith(\" \" + \$p))]|length>0" "${f}/${id}.json" >/dev/null 2>&1 && n_setup=$((n_setup + 1))
    done
  done
  note "  traces read: ${n_traces}; with a gateway span: ${n_gw}; with a ${SETUP_PATH} handler span: ${n_setup}"
  [[ "${n_setup}" -ge 1 && "${n_gw}" -ge 1 ]]
  check "bootstrap 47" "the search covers the setup requests and the gateway's spans" $?
  note "## bootstrap 47: the OTel Collector strips the query: no url.query attribute and no '?' in the URL attributes of gateway spans"
  printf '$ %s\n' "jq --arg g ${GATEWAY_SVC} \"\${JQ_GW_QUERY}\" <each trace above>   # service | span only" >>"${EV}"
  local gwq
  gwq="$(for f2 in "${f}"/*.json; do [[ -s "${f2}" ]] && jq -r --arg g "${GATEWAY_SVC}" "${JQ_GW_QUERY}" "${f2}" 2>/dev/null; done | sort | uniq -c)"
  note "  ${gwq:-none}"
  [[ "${n_gw}" -ge 1 && -z "${gwq}" ]]
  check "bootstrap 47" "no gateway span (of ${n_gw} traces with one) has url.query or a query in its URL" $? "${gwq//$'\n'/; }"
  hits=0
  local tokf
  for tokf in "${TMP}"/tok-*; do
    [[ -s "${tokf}" ]] || continue
    for f2 in "${f}"/*.json; do
      [[ -s "${f2}" ]] || continue
      if grep -qF -- "$(cat "${tokf}")" "${f2}"; then
        hits=$((hits + 1))
        token_spans "$(cat "${tokf}")" <"${f2}" | sed "s#^#  trace $(basename "${f2}" .json): #" | bs_redact | tee -a "${EV}" >/dev/null
      fi
    done
  done
  [[ "${hits}" -eq 0 ]]
  check "bootstrap 47" "no setup token in any span attribute of these traces" $? \
    "${hits} trace(s) carry a token (service | span | attribute above): a fragment link would keep it out; rerun with E2E_SETUP_LINK_FORM=fragment once auth serves one"
  for tokf in "${TMP}"/tok-"${B_FREE}"-*; do
    q="{ span.http.url =~ \".*$(head -c 6 "${tokf}").*\" || span.url.full =~ \".*$(head -c 6 "${tokf}").*\" || span.url.query =~ \".*$(head -c 6 "${tokf}").*\" || span.http.target =~ \".*$(head -c 6 "${tokf}").*\" }"
    printf '$ %s\n' "tempo 'api/search?q={ span.http.url =~ \".*<token prefix>.*\" || span.url.full ... || span.url.query ... || span.http.target ... }&start=<run start>'" >>"${EV}"
    v="$(tempo_count "${q}" "${start}" "${end}")"
    note "  traces: ${v:-error}"
    [[ "${v}" == 0 ]]
    check "bootstrap 47" "the Tempo search by the token prefix of ${B_FREE}'s link finds no trace" $? "${v:-search failed}"
  done
}

# tempo_count <TraceQL> <start> <end>: how many traces the search finds, or nothing when Tempo fails 3 times
# 10s apart (a restarting Tempo answers 503 through the service proxy). A JSON answer without "traces" is a
# failure too, never 0. Each failed attempt's reason goes to the evidence (status only, never the query).
tempo_count() {
  local i out n
  for i in 1 2 3; do
    if out="$(tempo "api/search?q=$(jq -rn --arg q "$1" '$q|@uri')&limit=20&start=$2&end=$3" 2>&1)" &&
      n="$(jq -er 'if has("traces") then (.traces // [] | length) else error("no traces field") end' <<<"${out}" 2>/dev/null)"; then
      printf '%s\n' "${n}"
      return 0
    fi
    note "  Tempo search attempt ${i} failed: $(head -c 160 <<<"${out}" | tr -d '\n' | sed -E 's/token[^ ]*/<redacted>/g')"
    [[ "${i}" -lt 3 ]] && sleep 10
  done
  return 1
}

# bootstrap 52: the quiet period, on settled Tenants, with the bootstrap objects.
bs_snapshot() {
  local t="$1" ns="tenant-$1" o
  snapshot "${t}"
  echo "secret/${GEN_SECRET} rv=$(k -n "${ns}" get secret "${GEN_SECRET}" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null)"
  for o in "networkpolicy/${EGRESS_NP}" "networkpolicy/${OPACCESS_NP}" "rolebinding/${OP_ROLEBINDING}"; do
    echo "${o} rv=$(k -n "${ns}" get "${o}" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null)"
  done
}

bs_quiet() {
  ev_open 84-quiet-period.txt "Quiet period on settled bootstrap Tenants: Tenant, children, routes, ${GEN_SECRET}, both policies, the RoleBinding (bootstrap 52)"
  local before now changed="" end
  load_blueprints
  before="$(for t in "${B_FREE}" "${B_SUB}"; do bs_snapshot "${t}"; done)"
  note "## snapshot ($(wc -l <<<"${before}") lines)"
  note "${before}"
  grep -q "^secret/${GEN_SECRET} rv=[0-9]" <<<"${before}" && grep -q "^networkpolicy/${EGRESS_NP} rv=[0-9]" <<<"${before}" &&
    grep -q "^networkpolicy/${OPACCESS_NP} rv=[0-9]" <<<"${before}" && grep -q "^rolebinding/${OP_ROLEBINDING} rv=[0-9]" <<<"${before}"
  check "bootstrap 52" "the snapshot holds ${GEN_SECRET}, ${EGRESS_NP}, ${OPACCESS_NP} and ${OP_ROLEBINDING}" $?
  end=$((SECONDS + QUIET_SECONDS))
  while ((SECONDS < end)); do
    sleep 15
    now="$(for t in "${B_FREE}" "${B_SUB}"; do bs_snapshot "${t}"; done)"
    if [[ "${now}" != "${before}" ]]; then changed="after $((QUIET_SECONDS - end + SECONDS))s"; break; fi
  done
  note "\$ diff <(snapshot before) <(snapshot after)"
  diff <(echo "${before}") <(echo "${now:-${before}}") | tee -a "${EV}"
  [[ -z "${changed}" ]]
  check "bootstrap 52" "nothing changed in ${QUIET_SECONDS}s on ${B_FREE} and ${B_SUB} (both activated, so no polling either)" $? "${changed:-unchanged}"
}

bs_timeline() {
  ev_open 86-status-timeline.txt "Every Tenant version the watch saw: bootstrap order and status per step (bootstrap 12, 15, 19, 26, 34)"
  stop_status_watch
  local tl="${TMP}/bs-timeline.txt" t
  timeline "${TL_RAW}" >"${tl}"
  note "\$ kubectl get tenants -l ${BS_LABEL}=true -w --output-watch-events -o json | jq -r \"\${JQ_TL}\"   # one line per resourceVersion"
  bs_redact <"${tl}" | tee -a "${EV}" >/dev/null
  for t in "${BS_TENANTS[@]}"; do
    note "  ${t}: $(tl_reasons "${t}" "${tl}")"
    tl_waits_for_ready "${t}" "${tl}"
    check "bootstrap 12" "${t}: WaitingForTenantReady before TenantReady, and no provisioning step before TenantReady True" $?
    tl_first_prov_pending "${t}" "${tl}"
    check "bootstrap 15" "${t}: adminProvisioned turns true in the same write as AdminProvisioned True/InvitationPending" $?
    tl_steady "${t}" "${tl}"
    check "bootstrap 19" "${t}: from TenantReady until invitationSent every version is Ready, TenantReady True, observedGeneration current" $?
  done
  for t in "${B_FREE}" "${B_SUB}"; do
    tl_act_monotonic "${t}" "${tl}"
    check "bootstrap 26" "${t}: adminActivated never goes back to false" $?
  done
  tl_resend_one_write "${B_SUB}" "${RESEND_V1}" "${tl}"
  check "bootstrap 34" "${B_SUB}: one status write sets invitationSent false and inviteResendHandled ${RESEND_V1}" $?
}

bs_teardown() {
  ev_open 87-teardown.txt "Teardown: the case Tenants deleted, their generated Secret goes with them (bootstrap 9)"
  local t
  for t in "${B_SMOKE}" "${B_NOINV}" "${B_OUT}"; do
    bs_save_tenant_logs "${t}"
    { tenant_json "${t}"; k -n "tenant-${t}" get "${BP_RESOURCE[${GEN_BP}]:-authservices}" -o json; } >>"${BS_LOGS}/objects-${t}.json" 2>/dev/null
  done
  cmd "k -n tenant-${B_NOINV} get secret ${GEN_SECRET} -o jsonpath='{.metadata.ownerReferences[*].kind}/{.metadata.ownerReferences[*].name}'"
  cmd "k delete tenant ${B_SMOKE} ${B_NOINV} ${B_OUT} --wait=false"
  for t in "${B_SMOKE}" "${B_NOINV}" "${B_OUT}"; do
    wait_until 300 "namespace tenant-${t} gone" bash -c "! kubectl --context ${CONTEXT} get namespace tenant-${t} >/dev/null 2>&1"
  done
  ! k -n "tenant-${B_NOINV}" get secret "${GEN_SECRET}" >/dev/null 2>&1
  check "bootstrap 9" "deleting Tenant ${B_NOINV} removed ${GEN_SECRET} with its namespace" $?
  note "  ${B_FREE} and ${B_SUB} stay for inspection; the next run's bs_setup deletes them."
}

# Run by main after operator_log_report: the full logs, events and objects, grepped for every registered value.
bootstrap_log_report() {
  ev_open 82-leak-scan.txt "No admin personal data or secret in any log, event or Tenant status (bootstrap 11, 46, 47)"
  local f src hits t
  for t in "${B_FREE}" "${B_SUB}"; do bs_save_tenant_logs "${t}"; done
  bs_save_logs "${OP_NS}" "app.kubernetes.io/name=${ENS_DEPLOY}" extended-namespace-operator
  bs_save_deploy_logs "${NEXUS_OPERATORS_NS}" "nexus-${HOOK_PROVISION_BP}-operator" "helm-operator-${HOOK_PROVISION_BP}"
  bs_save_deploy_logs "${NEXUS_OPERATORS_NS}" "nexus-${HOOK_INVITE_BP}-operator" "helm-operator-${HOOK_INVITE_BP}"
  bs_save_logs envoy-gateway-system "app.kubernetes.io/name=envoy,app.kubernetes.io/component=proxy" envoy
  bs_save_logs "${MAIL_NS}" "${MAIL_POD_SELECTOR}" mailpit
  cp "${OPLOG}" "${BS_LOGS}/tenant-operator.log" 2>/dev/null
  k get events -A -o json >"${BS_LOGS}/events.json" 2>/dev/null
  k get tenants -o json | jq '.items[]|{name: .metadata.name, status}' >"${BS_LOGS}/tenant-status.json" 2>/dev/null
  note "collected into a private directory (never copied here):"
  for f in "${BS_LOGS}"/*; do note "  $(basename "${f}"): $(wc -l <"${f}") lines"; done
  note "\$ leak_scan <each file>   # 'file:line kind' per registered value; the kinds are token, password, jwt, jwt64, email and name"
  for f in "${BS_LOGS}"/*.log "${BS_LOGS}"/events.json "${BS_LOGS}"/tenant-status.json "${BS_LOGS}"/objects-*.json; do
    [[ -e "${f}" ]] || continue
    src="$(basename "${f}")"
    hits="$(leak_scan "${f}" | sed "s#^${BS_LOGS}/##")"
    if [[ "${src}" == objects-* ]]; then hits="$(grep -E ' (token|password|jwt|jwt64)$' <<<"${hits}")"; fi   # the Tenant spec holds the admin, by design
    note "  ${src}: $(grep -c . <<<"${hits}") hit(s) $(awk '{print $2}' <<<"${hits}" | sort | uniq -c | tr -s ' \n' ' ')"
    case "${src}" in
      *.log) [[ -z "$(grep -E ' (email|name)$' <<<"${hits}")" ]]; check "bootstrap 46" "${src}: no admin email or name" $? ;;
    esac
    [[ -z "$(grep -E ' (token|password)$' <<<"${hits}")" ]]
    check "bootstrap 47" "${src}: no setup token or password" $?
    [[ -z "$(grep -E ' (jwt|jwt64)$' <<<"${hits}")" ]]
    check "bootstrap 11" "${src}: no ${GEN_KEY} value" $?
  done
  printf '$ %s\n' "grep -ciE '(jwt|${GEN_KEY})[^\\n]{0,40}(length|len|bytes)' <every log>" >>"${EV}"
  hits="$(cat "${BS_LOGS}"/*.log 2>/dev/null | grep -ciE "(jwt|${GEN_KEY})[^\"]{0,40}\"?[[:space:]]*:?[[:space:]]*\"?(length|len|bytes)")"
  note "  ${hits}"
  [[ "${hits}" -eq 0 ]]
  check "bootstrap 11" "no log names the key's length" $?

  note "## bootstrap 47: Envoy's access log writes paths without the query string"
  bs_cmd "k get envoyproxy -A -o json | jq -c '.items[]|{name: .metadata.name, accessLog: .spec.telemetry.accessLog}'"
  k get envoyproxy -A -o json | jq -e '[.items[].spec.telemetry.accessLog|tostring|select(contains("REQ_WITHOUT_QUERY"))]|length>=1' >/dev/null
  check "bootstrap 47" "the EnvoyProxy access-log format uses %REQ_WITHOUT_QUERY(...)%" $?
  printf '$ %s\n' "grep -c 'token=' envoy.log; grep -c '\"${SETUP_PATH}\"' envoy.log" >>"${EV}"
  hits="$(grep -c 'token=' "${BS_LOGS}/envoy.log" 2>/dev/null)"
  note "  token= in ${hits:-0} line(s); requests to ${SETUP_PATH}: $(grep -c "\"${SETUP_PATH}\"" "${BS_LOGS}/envoy.log" 2>/dev/null)"
  [[ "${hits:-0}" -eq 0 ]] && grep -q "\"${SETUP_PATH}\"" "${BS_LOGS}/envoy.log" 2>/dev/null
  check "bootstrap 47" "the Envoy log has our ${SETUP_PATH} requests and no 'token=' anywhere" $?

  note "## bootstrap 20, 46: the tenant operator's onboarding log lines carry the tenant"
  printf '$ %s\n' "jq -R -c 'fromjson? | select(has(\"step\"))' tenant-operator.log | jq -s 'group_by(.tenant)|map({tenant: .[0].tenant, lines: length})'" >>"${EV}"
  hits="$(jq -R -c 'fromjson? | select(has("step"))' "${BS_LOGS}/tenant-operator.log" 2>/dev/null | jq -sc 'group_by(.tenant)|map({tenant: (.[0].tenant // ""), lines: length})')"
  note "  ${hits:-[]}"
  jq -e --arg a "${B_FREE}" --arg b "${B_SUB}" '(map(select(.tenant==""))|length==0) and (map(.tenant)|index($a)) and (map(.tenant)|index($b))' <<<"${hits}" >/dev/null 2>&1
  check "bootstrap 20" "every onboarding log line names its Tenant, and both ${B_FREE} and ${B_SUB} have lines" $?
  note "  The scan of every evidence file in this directory for these values is in 69-e2e-summary.txt."
}

# Run by summary: every evidence file, for every registered value.
bs_summary_checks() {
  [[ "${BOOTSTRAP_RAN}" -eq 1 || "${HARDENING_RAN:-0}" -eq 1 ]] || return 0
  local hits rc
  printf '$ %s\n' "leak_scan \$(evidence_files)   # run tokens, passwords, JWT values, admin emails and names; file:line kind only" >>"${EV}"
  hits="$(cd "${EVIDENCE_DIR}" && leak_scan $(evidence_files))"
  [[ -z "${hits}" ]]
  rc=$?
  note "  ${hits:-none}"
  check "hygiene" "no run token, password, JWT value or admin email or name in any evidence file the e2e writes (40 to 89)" "${rc}" "${hits//$'\n'/, }"
  ((rc == 0)) && return 0
  # The FAIL stands. We still scrub the copies so no registered value stays on disk.
  printf '$ %s\n' "bs_scrub <each file above>   # every registered value replaced by its redacted form, in place" >>"${EV}"
  (cd "${EVIDENCE_DIR}" && bs_scrub $(cut -d: -f1 <<<"${hits}" | sort -u))
  hits="$(cd "${EVIDENCE_DIR}" && leak_scan $(evidence_files))"
  [[ -z "${hits}" ]]
  check "hygiene" "after the scrub, no registered value is left in any evidence file (the FAIL above stands)" $? "${hits//$'\n'/, }"
}

# bs_scrub <file ...>: rewrites each file through bs_redact in place, keeping its mode. The line count is unchanged,
# so the file:line references in the FAIL above still point at the right lines.
bs_scrub() {
  local f
  for f in "$@"; do
    [[ -f "${f}" ]] || continue
    bs_redact <"${f}" >"${f}.scrub" && cat "${f}.scrub" >"${f}"
    rm -f "${f}.scrub"
  done
}

# ---------------------------------------------------------------------------------------------------
# Cleanup (called from tenant-e2e.sh's EXIT trap) and self-tests

# bs_cleanup: stops the watch and the port-forward, puts back the operator's arguments and Mailpit's replicas,
# and deletes our probe pods. It runs on every exit path, before TMP goes.
bs_cleanup() {
  local p
  stop_status_watch
  mailpit_pf_stop
  if [[ "${GATEWAY_PATCHED}" -eq 1 && -s "${OP_ARGS_BACKUP}" ]]; then
    echo "==> restoring the ${OP_DEPLOY} arguments" >&2
    k -n "${OP_NS}" patch deploy "${OP_DEPLOY}" --type=json \
      -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/$(manager_index)/args\",\"value\":$(cat "${OP_ARGS_BACKUP}")}]" >&2 ||
      echo "==> restore failed; rerun hack/deploy-operator.sh tenant" >&2
    GATEWAY_PATCHED=0
  fi
  if [[ "${MAIL_SCALED_DOWN}" -eq 1 ]]; then
    echo "==> restoring ${MAIL_DEPLOY} to ${MAIL_REPLICAS} replicas" >&2
    k -n "${MAIL_NS}" scale deploy/"${MAIL_DEPLOY}" --replicas="${MAIL_REPLICAS}" >&2 || true
    MAIL_SCALED_DOWN=0
  fi
  ens_reserved_delete
  for p in "${DEBUG_PODS[@]}"; do k -n "${p%%/*}" delete pod "${p#*/}" --wait=false --grace-period=0 >/dev/null 2>&1; done
  DEBUG_PODS=()
}

# bs_self_test: run inside tenant-e2e.sh's self_test, so it uses its t helper and counters. Never name a local
# n or fails here: t counts with those.
bs_self_test() {
  local saved_values="${BS_VALUES}" saved_run="${BS_RUN_ID}" d="${TMP}/st8" tok tok2 txt out f
  mkdir -p "${d}"
  BS_VALUES="${d}/values" BS_RUN_ID=st
  : >"${BS_VALUES}"
  t "activation_limit: a new invitation gets the minimum" pass test "$(ACTIVATION_SECONDS=60 activation_limit 100)" -eq 60
  t "activation_limit: 13 minutes after it, one 78s interval" pass test "$(ACTIVATION_SECONDS=60 activation_limit 780)" -eq 93
  t "activation_limit: never more than the 10 minute maximum" pass test "$(ACTIVATION_SECONDS=60 activation_limit 999999999)" -eq 615
  tok='abcdefghijklmnopqrstuvwxyzABCDEFGHIJ0123456'   # 43 characters of base64url
  tok2='ZYXWVUTSRQPONMLKJIHGFEDCBAzyxwvutsrqponm_-9'
  bs_remember token "${tok}"
  bs_remember email "$(bs_admin_email delta)"
  bs_remember name Odessa
  bs_remember name Ada
  bs_remember password 'Pw3xampleOnlyForTest'

  # Registration and redaction.
  t "bs_remember refuses an empty value" fail bs_remember token ""
  t "bs_remember refuses a value with a tab" fail bs_remember token $'a\tb'
  bs_remember token "${tok}"
  t "bs_remember keeps one line per value" pass test "$(grep -c "${tok}" "${BS_VALUES}")" -eq 1
  t "tok_show: 6 characters and the length" pass test "$(tok_show "${tok}")" == 'abcdef...(43)'
  t "tok_show never shows a 7th character" fail grep -qF "${tok:0:7}" <<<"$(tok_show "${tok}")"
  txt="link https://delta.127.0.0.1.nip.io/setup?token=${tok} and again ${tok}; to $(bs_admin_email delta | tr a-z A-Z), Dear Odessa, pw Pw3xampleOnlyForTest; Adapter stays"
  out="$(bs_redact <<<"${txt}")"
  t "bs_redact removes every occurrence of the token" fail grep -qF "${tok}" <<<"${out}"
  t "bs_redact shows the token as its prefix and length, twice" pass test "$(grep -oF 'abcdef...(43)' <<<"${out}" | wc -l)" -eq 2
  t "bs_redact removes the email in any case" fail grep -qi "delta-admin-st" <<<"${out}"
  t "bs_redact removes the admin name and the password" fail grep -qE 'Odessa|Pw3xample' <<<"${out}"
  t "bs_redact keeps other words" pass grep -q 'Adapter stays' <<<"${out}"
  : >"${d}/empty"
  t "bs_redact with no registry keeps the text (redact_pii aside)" pass test "$(BS_VALUES="${d}/empty" bs_redact <<<'plain text abc')" == 'plain text abc'
  t "secret_scan passes our evidence formats (sha256 line, token prefix)" fail test -n \
    "$(printf '%s\n' "uid=u rv=1 type=Opaque keys=JWT_SECRET bytes=43 alphabet=base64url sha256 $(printf x | sha256sum | cut -d' ' -f1)" "token $(tok_show "${tok}")" >"${d}/ev.txt"; secret_scan "${d}/ev.txt")"

  # leak_scan: positions and kinds only.
  printf '%s\n' 'clean line' "a ${tok} b" '{"msg":"x","email":"DELTA-ADMIN-st@example.com"}' 'the metadata of Odessa' 'metadata only' "\$ grep Odessa" 'PASS [bootstrap 1] Odessa' "\$ x ${tok}" >"${d}/log"
  out="$(leak_scan "${d}/log" | sed 's#.*/##')"
  t "leak_scan finds the token, the email (any case) and the name, as file:line kind" pass test "$(tr '\n' ' ' <<<"${out}")" == "log:2 token log:3 email log:4 name log:8 token "
  t "leak_scan never prints the value" fail grep -qF "${tok}" <<<"$(leak_scan "${d}/log")"
  t "leak_scan: 'Ada' does not match inside 'metadata' (whole words for names)" fail grep -q 'log:5 ' <<<"${out}"
  t "leak_scan with an empty registry finds nothing" pass test -z "$(BS_VALUES="${d}/empty" leak_scan "${d}/log")"
  printf 'token\t\n' >"${d}/blank"
  t "leak_scan ignores an empty value (an empty pattern would match every line)" pass test -z "$(BS_VALUES="${d}/blank" leak_scan "${d}/log")"

  # The link and the token.
  local h=delta.127.0.0.1.nip.io
  t "link_from_text: one link" pass test "$(link_from_text "${h}" /setup <<<"Open https://${h}/setup?token=${tok}.")" == "https://${h}/setup?token=${tok}"
  t "link_from_text: the same link twice is one" pass test -n "$(link_from_text "${h}" /setup <<<"https://${h}/setup?token=${tok} https://${h}/setup?token=${tok}")"
  t "link_from_text: two different links give nothing" fail test -n "$(link_from_text "${h}" /setup <<<"https://${h}/setup?token=${tok} https://${h}/setup?token=${tok2}")"
  t "link_from_text: another host gives nothing" fail test -n "$(link_from_text "${h}" /setup <<<"https://kilo.127.0.0.1.nip.io/setup?token=${tok}")"
  t "link_from_text: a host that only looks alike (dot as any character)" fail test -n "$(link_from_text "${h}" /setup <<<"https://deltax127.0.0.1.nip.io/setup?token=${tok}")"
  t "link_from_text: the fragment form" pass test -n "$(link_from_text "${h}" /setup <<<"https://${h}/setup#token=${tok}")"
  t "link_form query" pass test "$(link_form "https://${h}/setup?token=x")" == query
  t "link_form fragment" pass test "$(link_form "https://${h}/setup#token=x")" == fragment
  t "token_from_link" pass test "$(token_from_link "https://${h}/setup?token=${tok}")" == "${tok}"
  t "token_from_link decodes %2D" pass test "$(token_from_link "https://${h}/setup?token=ab%2Dcd")" == ab-cd
  t "token_ok on 43 base64url characters" pass token_ok "${tok}"
  t "token_ok on 42 characters" fail token_ok "${tok:1}"
  t "token_ok on a '+' (plain base64)" fail token_ok "${tok:1}+"
  t "link_hosts" pass test "$(link_hosts <<<"x https://${h}/setup?token=${tok} y")" == "${h}"

  # Mailpit: recipients.
  local ml
  ml='{"messages_count":2,"total":9,"messages":[{"ID":"1","To":null},{"ID":"3","To":[{"Address":"delta-admin-st@example.com"}]}]}'
  t "JQ_SEARCH_COUNT: messages_count, even with a null To" pass test "$(jq -r "${JQ_SEARCH_COUNT}" <<<"${ml}")" == 2
  t "JQ_SEARCH_COUNT: zero matches is 0" pass test "$(jq -r "${JQ_SEARCH_COUNT}" <<<'{"messages_count":0,"messages":[]}')" == 0
  t "JQ_SEARCH_COUNT: an answer without messages_count is an error" fail jq -r "${JQ_SEARCH_COUNT}" <<<'{"messages":[]}'
  t "JQ_SEARCH_COUNT: an error body is an error" fail jq -r "${JQ_SEARCH_COUNT}" <<<'{"Error":"x"}'
  t "JQ_SEARCH_IDS: every returned ID, null To or not" pass test "$(jq -c "${JQ_SEARCH_IDS}" <<<"${ml}")" == '["1","3"]'
  t "mail_search_path: to: with the quoted address, URL-encoded" pass test "$(mail_search_path delta-admin-st@example.com)" == \
    '/api/v1/search?limit=1000&query=to%3A%22delta-admin-st%40example.com%22'
  out=""; for tok2 in "${BS_TENANTS[@]}"; do for f in "${BS_TENANTS[@]}"; do [[ "${tok2}" != "${f}" && "${f}" == *"${tok2}" ]] && out+="${tok2}<${f} "; done; done
  t "no tenant name ends another (to: is a substring match)" pass test -z "${out}"

  # The welcome email.
  local msg="${d}/msg.json" url="https://${h}" body
  body="Hello Odessa,%nyour workspace is ready at ${url}.%nSet your password: ${url}/setup?token=${tok}%nThe link expires at 2026-12-16T10:00:00Z.%nWe never send passwords by email."
  body="${body//%n/$'\n'}"
  jq -n --arg to "$(bs_admin_email delta)" --arg b "${body}" --arg s "Welcome to ${PRODUCT_NAME}" '{ID:"1",From:{Address:"no-reply@example.com"},To:[{Address:$to}],Subject:$s,Text:$b,HTML:""}' >"${msg}"
  t "welcome_check on a good message" pass welcome_check "${msg}" delta "${url}"
  wc_mut() { jq "$1" "${msg}" >"${d}/mut.json"; welcome_check "${d}/mut.json" delta "${url}"; }
  t "welcome_check: another subject" fail wc_mut '.Subject="Welcome"'
  t "welcome_check: no first name" fail wc_mut '.Text|=sub("Odessa";"there")'
  t "welcome_check: no tenant URL" fail wc_mut '.Text|=sub("ready at https://[^ ]+\\.";"ready.")'
  t "welcome_check: the link on another host" fail wc_mut '.Text|=sub("https://delta\\.127\\.0\\.0\\.1\\.nip\\.io/setup";"https://kilo.127.0.0.1.nip.io/setup")'
  t "welcome_check: a second, different link" fail wc_mut ".Text+=\"\\nor ${url}/setup?token=${tok2}\""
  t "welcome_check: a short token" fail wc_mut '.Text|=sub("token=abcdef";"token=bcdef")'
  t "welcome_check: a password in the body" fail wc_mut '.Text+="\npassword: hunter2hunter2"'
  t "welcome_check: two recipients" fail wc_mut '.To+=[{Address:"other@example.com"}]'
  t "welcome_check: no expiry" fail wc_mut '.Text|=sub("The link expires at [^\n]+";"")'
  t "welcome_check: the fragment form when query is expected" fail wc_mut '.Text|=sub("setup\\?token";"setup#token")'
  t "welcome_check: an HTML part with a different link" fail wc_mut ".HTML=\"<a href=\\\"${url}/setup?token=${tok2}\\\">x</a>\""
  t "welcome_check: an HTML part with the same link (&amp; escaped)" pass wc_mut ".HTML=\"<a href=\\\"${url}/setup?token=${tok}&amp;x=1\\\">x</a>\""

  # The setup page.
  local hd="${d}/h" tf="${d}/tok"
  printf '%s' "${tok}" >"${tf}"
  printf 'HTTP/2 200\r\ncontent-type: text/html\r\ncache-control: no-store\r\nreferrer-policy: no-referrer\r\ncontent-security-policy: %s\r\nx-content-type-options: nosniff\r\n\r\n' "${CSP_WANT}" >"${hd}"
  t "setup_headers_ok on auth's headers" pass setup_headers_ok "${hd}" "${tf}"
  hd_mut() { sed "$1" "${hd}" >"${hd}.m"; setup_headers_ok "${hd}.m" "${tf}"; }
  t "setup_headers_ok: no Cache-Control" fail hd_mut '/cache-control/d'
  t "setup_headers_ok: Cache-Control no-cache" fail hd_mut 's/no-store/no-cache/'
  t "setup_headers_ok: Cache-Control private, no-store" pass hd_mut 's/no-store/private, no-store/'
  t "setup_headers_ok: Referrer-Policy origin" fail hd_mut 's/no-referrer/origin/'
  t "setup_headers_ok: a CSP with scripts allowed" fail hd_mut "s/default-src 'none'/default-src 'none'; script-src 'self'/"
  t "setup_headers_ok: no nosniff" fail hd_mut '/x-content-type-options/d'
  t "setup_headers_ok: the token in a header" fail hd_mut "s#^content-type: text/html#location: /x?token=${tok}#"
  t "setup_headers_ok: status 500" fail hd_mut 's#HTTP/2 200#HTTP/2 500#'
  printf '<html><body><form method="post" action="/setup"><input type="hidden" name="token" value="%s"><input type="password" name="password"></form></body></html>' "${tok}" >"${d}/form.html"
  t "form_ok: the hidden token and a password input" pass form_ok "${d}/form.html" "${tf}" query
  sed "s/${tok}/${tok2}/" "${d}/form.html" >"${d}/form2.html"
  t "form_ok: another token in the hidden field" fail form_ok "${d}/form2.html" "${tf}" query
  sed 's/type="password"/type="text"/' "${d}/form.html" >"${d}/form3.html"
  t "form_ok: no password input" fail form_ok "${d}/form3.html" "${tf}" query
  t "form_ok (fragment): the page must not hold the token" fail form_ok "${d}/form.html" "${tf}" fragment

  # The status timeline.
  local tl="${d}/tl"
  printf '%s\n' \
    'delta rv=1 gen=1 og=- phase=- tr=- ap=-/- prov=false inv=false act=false resend=-' \
    'delta rv=2 gen=1 og=1 phase=Provisioning tr=False ap=False/WaitingForTenantReady prov=false inv=false act=false resend=-' \
    'delta rv=3 gen=1 og=1 phase=Ready tr=True ap=False/WaitingForTenantReady prov=false inv=false act=false resend=-' \
    'delta rv=4 gen=1 og=1 phase=Ready tr=True ap=True/InvitationPending prov=true inv=false act=false resend=-' \
    'delta rv=5 gen=1 og=1 phase=Ready tr=True ap=True/InvitationSent prov=true inv=true act=false resend=-' \
    'delta rv=6 gen=2 og=2 phase=Provisioning tr=False ap=True/InvitationSent prov=true inv=true act=false resend=-' \
    'delta rv=7 gen=2 og=2 phase=Ready tr=True ap=True/InvitationSent prov=true inv=false act=false resend=r1' \
    'delta rv=8 gen=2 og=2 phase=Ready tr=True ap=True/AdminActivated prov=true inv=true act=true resend=r1' >"${tl}"
  t "tl_waits_for_ready on a good run" pass tl_waits_for_ready delta "${tl}"
  t "tl_waits_for_ready: provisioned before TenantReady" fail tl_waits_for_ready delta <(sed '3,4s/tr=True/tr=False/' "${tl}")
  t "tl_waits_for_ready: never WaitingForTenantReady" fail tl_waits_for_ready delta <(sed 's#ap=False/WaitingForTenantReady#ap=-/-#' "${tl}")
  t "tl_waits_for_ready: no lines for the Tenant" fail tl_waits_for_ready kilo "${tl}"
  t "tl_first_prov_pending on a good run" pass tl_first_prov_pending delta "${tl}"
  t "tl_first_prov_pending: provisioned with reason InvitationSent at once" fail tl_first_prov_pending delta <(sed '4d' "${tl}")
  t "tl_steady on a good run (the plan change comes after the invite)" pass tl_steady delta "${tl}"
  t "tl_steady: Degraded before the invite" fail tl_steady delta <(sed '4s/phase=Ready/phase=Degraded/' "${tl}")
  t "tl_steady: a stale observedGeneration before the invite" fail tl_steady delta <(sed '4s/og=1/og=0/' "${tl}")
  t "tl_act_monotonic on a good run" pass tl_act_monotonic delta "${tl}"
  t "tl_act_monotonic: activated, then not" fail tl_act_monotonic delta <(cat "${tl}"; echo 'delta rv=9 gen=2 og=2 phase=Ready tr=True ap=True/AdminActivated prov=true inv=true act=false resend=r1')
  t "tl_resend_one_write on a good run" pass tl_resend_one_write delta r1 "${tl}"
  t "tl_resend_one_write: inviteResendHandled before invitationSent false (two writes)" fail tl_resend_one_write delta r1 <(sed '7s/inv=false/inv=true/' "${tl}")
  t "tl_resend_one_write: a value never handled" fail tl_resend_one_write delta r9 "${tl}"
  t "tl_reasons" pass test "$(tl_reasons delta "${tl}")" == '-/- -> False/WaitingForTenantReady -> True/InvitationPending -> True/InvitationSent -> True/AdminActivated'
  printf '%s\n' '{"type":"ADDED","object":{"metadata":{"name":"delta","resourceVersion":"4","generation":1},"status":{"phase":"Ready","observedGeneration":1,"adminProvisioned":true,"conditions":[{"type":"TenantReady","status":"True"},{"type":"AdminProvisioned","status":"True","reason":"InvitationPending"}]}}}' \
    '{"type":"MODIFIED","object":{"metadata":{"name":"delta","resourceVersion":"4","generation":1},"status":{}}}' '{"type":"MODIFIED","object":{"metadata":{"na' >"${d}/watch.json"
  t "timeline: one line per resourceVersion, a truncated last object ignored" pass test "$(timeline "${d}/watch.json")" == \
    'delta rv=4 gen=1 og=1 phase=Ready tr=True ap=True/InvitationPending prov=true inv=false act=false resend=-'

  # Rules on objects.
  local tj='{"metadata":{"generation":2},"status":{"phase":"Ready","observedGeneration":2,"adminProvisioned":true,"invitationSent":true,"adminActivated":false,"conditions":[{"type":"TenantReady","status":"True"},{"type":"AdminProvisioned","status":"True","reason":"InvitationSent"}]}}'
  t "JQ_SETTLED_PENDING on a settled pending Tenant" pass jq -e "${JQ_SETTLED_PENDING}" <<<"${tj}"
  t "JQ_SETTLED_PENDING: activated" fail jq -e "${JQ_SETTLED_PENDING}" <<<"$(jq -c '.status.adminActivated=true' <<<"${tj}")"
  t "JQ_SETTLED_PENDING: reason InvitationFailed" fail jq -e "${JQ_SETTLED_PENDING}" <<<"$(jq -c '.status.conditions[1].reason="InvitationFailed"' <<<"${tj}")"
  local sj
  sj='{"type":"Opaque","data":{"JWT_SECRET":"eA=="},"metadata":{"uid":"S1","labels":{"app.kubernetes.io/managed-by":"tlm-tenant-operator","tlm.quantaspace.com/tenant":"delta","tlm.quantaspace.com/generated-for":"auth"},"ownerReferences":[{"apiVersion":"tlm.quantaspace.com/v1alpha1","kind":"Tenant","name":"delta","uid":"U1","controller":true}]}}'
  gs() { jq -e --arg t delta --arg uid U1 --arg bp auth --arg key JWT_SECRET "${JQ_GEN_SECRET_META}" <<<"$1"; }
  t "JQ_GEN_SECRET_META on the generated Secret" pass gs "${sj}"
  t "JQ_GEN_SECRET_META: a second key" fail gs "$(jq -c '.data.OTHER="eA=="' <<<"${sj}")"
  t "JQ_GEN_SECRET_META: owner without controller" fail gs "$(jq -c '.metadata.ownerReferences[0].controller=false' <<<"${sj}")"
  t "JQ_GEN_SECRET_META: another Tenant's uid" fail gs "$(jq -c '.metadata.ownerReferences[0].uid="U2"' <<<"${sj}")"
  t "JQ_GEN_SECRET_META: no generated-for label" fail gs "$(jq -c 'del(.metadata.labels["tlm.quantaspace.com/generated-for"])' <<<"${sj}")"
  t "JQ_GEN_SECRET_META: a second owner" fail gs "$(jq -c '.metadata.ownerReferences+=[{"kind":"ConfigMap","name":"x"}]' <<<"${sj}")"
  local ej='[{"name":"JWT_SECRET","valueFrom":{"secretKeyRef":{"name":"auth-jwt","key":"JWT_SECRET"}}}]'
  ge() { jq -e --arg s auth-jwt --arg k JWT_SECRET "${JQ_GEN_ENV}" <<<"$1" >/dev/null; }
  t "JQ_GEN_ENV: one secretKeyRef entry" pass ge "${ej}"
  t "JQ_GEN_ENV: a literal value beside the secretKeyRef" fail ge "$(jq -c '.[0].value="x"' <<<"${ej}")"
  t "JQ_GEN_ENV: a second entry (another container, a literal)" fail ge "$(jq -c '.+[{"name":"JWT_SECRET","value":"x"}]' <<<"${ej}")"
  t "JQ_GEN_ENV: optional secretKeyRef" fail ge "$(jq -c '.[0].valueFrom.secretKeyRef.optional=true' <<<"${ej}")"
  t "JQ_GEN_ENV: another Secret" fail ge "$(jq -c '.[0].valueFrom.secretKeyRef.name="other"' <<<"${ej}")"
  t "JQ_GEN_ENV: no entry" fail ge '[]'
  unset -f ge

  # bs_summary_checks: a leak FAILs with file:line, the copies are scrubbed, and the FAIL stands.
  mkdir -p "${d}/sev"
  printf '%s\n' 'line one' "{\"msg\":\"x\",\"url\":\"/setup?token=${tok}\"}" 'line three' >"${d}/sev/53-operator.log"
  printf '%s\n' 'clean' >"${d}/sev/70-bootstrap-setup.txt"
  chmod 640 "${d}/sev/53-operator.log"
  out="$(cd "${d}/sev" && check() { echo "$1|$3|${4:-}"; }; note() { :; }; EV=/dev/null EVIDENCE_DIR="${d}/sev" BOOTSTRAP_RAN=1 bs_summary_checks)"
  t "bs_summary_checks: the leak FAILs, naming the file and line" pass test "$(sed -n 1p <<<"${out}")" == "hygiene|1|53-operator.log:2 token"
  t "bs_summary_checks: after the scrub, nothing is left" pass test "$(sed -n 2p <<<"${out}")" == "hygiene|0|"
  t "bs_scrub: the token is gone from the evidence copy" fail grep -qF "${tok}" "${d}/sev/53-operator.log"
  t "bs_scrub: the token shows as its redacted form" pass grep -qF 'token=abcdef...(43)' "${d}/sev/53-operator.log"
  t "bs_scrub: the line count is unchanged" pass test "$(wc -l <"${d}/sev/53-operator.log")" -eq 3
  t "bs_scrub: the file mode is kept" pass test "$(stat -c %a "${d}/sev/53-operator.log")" == 640
  t "bs_scrub: a clean file is untouched" pass test "$(cat "${d}/sev/70-bootstrap-setup.txt")" == clean
  out="$(cd "${d}/sev" && check() { echo "$1|$3"; }; note() { :; }; EV=/dev/null EVIDENCE_DIR="${d}/sev" BOOTSTRAP_RAN=1 bs_summary_checks)"
  t "bs_summary_checks on clean evidence: one PASS, no scrub" pass test "${out}" == "hygiene|0"
  out="$(cd "${d}/sev" && check() { echo "$1|$3"; }; note() { :; }; EV=/dev/null EVIDENCE_DIR="${d}/sev" BOOTSTRAP_RAN=0 bs_summary_checks)"
  t "bs_summary_checks without the bootstrap group checks nothing" pass test -z "${out}"
  local npj
  npj='{"spec":{"podSelector":{"matchExpressions":[{"key":"tlm.quantaspace.com/service","operator":"In","values":["notification"]}]},"policyTypes":["Egress"],"egress":[{"to":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"platform-mail"}},"podSelector":{"matchLabels":{"app.kubernetes.io/name":"mailpit"}}}],"ports":[{"protocol":"TCP","port":1025}]}]}}'
  egr() { jq -e --arg label "${SVC_LABEL}" --argjson svcs '["notification"]' --arg mailns "${MAIL_NS}" --arg port 1025 "${JQ_EGRESS_NP}" <<<"$1"; }
  t "JQ_EGRESS_NP on the operator's policy" pass egr "${npj}"
  t "JQ_EGRESS_NP: the UI port too" fail egr "$(jq -c '.spec.egress[0].ports+=[{"protocol":"TCP","port":8025}]' <<<"${npj}")"
  t "JQ_EGRESS_NP: any pod in platform-mail" fail egr "$(jq -c 'del(.spec.egress[0].to[0].podSelector)' <<<"${npj}")"
  t "JQ_EGRESS_NP: an extra ipBlock peer" fail egr "$(jq -c '.spec.egress[0].to+=[{"ipBlock":{"cidr":"0.0.0.0/0"}}]' <<<"${npj}")"
  t "JQ_EGRESS_NP: auth selected too" fail egr "$(jq -c '.spec.podSelector.matchExpressions[0].values+=["auth"]' <<<"${npj}")"
  t "JQ_EGRESS_NP: a second egress rule" fail egr "$(jq -c '.spec.egress+=[{"ports":[{"protocol":"TCP","port":443}]}]' <<<"${npj}")"
  t "JQ_EGRESS_NP: Ingress too" fail egr "$(jq -c '.spec.policyTypes=["Ingress","Egress"]' <<<"${npj}")"
  local oaj
  oaj='{"spec":{"podSelector":{"matchExpressions":[{"key":"tlm.quantaspace.com/service","operator":"In","values":["notification","auth"]}]},"policyTypes":["Ingress"],"ingress":[{"from":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"tlm-system"}},"podSelector":{"matchLabels":{"app.kubernetes.io/name":"tlm-tenant-operator"}}}],"ports":[{"protocol":"TCP","port":8443}]}]}}'
  oa() { jq -e --arg label "${SVC_LABEL}" --argjson svcs '["auth","notification"]' --argjson ports '[8443,8443]' "${JQ_OPACCESS_NP}" <<<"$1"; }
  t "JQ_OPACCESS_NP on the operator's policy" pass oa "${oaj}"
  t "JQ_OPACCESS_NP: every pod in tlm-system" fail oa "$(jq -c 'del(.spec.ingress[0].from[0].podSelector)' <<<"${oaj}")"
  t "JQ_OPACCESS_NP: another port" fail oa "$(jq -c '.spec.ingress[0].ports+=[{"protocol":"TCP","port":9090}]' <<<"${oaj}")"
  t "JQ_OPACCESS_NP: workspace selected" fail oa "$(jq -c '.spec.podSelector.matchExpressions[0].values+=["workspace"]' <<<"${oaj}")"
  t "JQ_ROLEBINDING on the operator's binding" pass jq -e --arg role "${SECRETS_ROLE}" "${JQ_ROLEBINDING}" <<<'{"roleRef":{"apiGroup":"rbac.authorization.k8s.io","kind":"ClusterRole","name":"tlm-tenant-operator-tenant-secrets"},"subjects":[{"kind":"ServiceAccount","name":"tlm-tenant-operator","namespace":"tlm-system"}]}'
  t "JQ_ROLEBINDING: bound to cluster-admin" fail jq -e --arg role "${SECRETS_ROLE}" "${JQ_ROLEBINDING}" <<<'{"roleRef":{"apiGroup":"rbac.authorization.k8s.io","kind":"ClusterRole","name":"cluster-admin"},"subjects":[{"kind":"ServiceAccount","name":"tlm-tenant-operator","namespace":"tlm-system"}]}'
  t "JQ_SECRETS_ROLE on get, create, patch, delete" pass jq -e "${JQ_SECRETS_ROLE}" <<<'{"rules":[{"apiGroups":[""],"resources":["secrets"],"verbs":["patch","get","delete","create"]}]}'
  t "JQ_SECRETS_ROLE: list added" fail jq -e "${JQ_SECRETS_ROLE}" <<<'{"rules":[{"apiGroups":[""],"resources":["secrets"],"verbs":["patch","get","delete","create","list"]}]}'
  t "JQ_SECRETS_ROLE: configmaps too" fail jq -e "${JQ_SECRETS_ROLE}" <<<'{"rules":[{"apiGroups":[""],"resources":["secrets","configmaps"],"verbs":["patch","get","delete","create"]}]}'
  local bps
  bps='{"items":[{"metadata":{"name":"auth"},"spec":{"generatedSecrets":[{"name":"auth-jwt","key":"JWT_SECRET"}],"onboarding":{"provisionAdmin":{"path":"/users","servicePort":8443,"setupPath":"/setup"},"adminStatus":{"path":"/users/status","servicePort":8443}}}},
    {"metadata":{"name":"notification"},"spec":{"platformEgress":["mail"],"onboarding":{"inviteAdmin":{"path":"/welcome","servicePort":8443}}}},
    {"metadata":{"name":"e2e-onboarding"},"spec":{"platformEgress":["mail"],"onboarding":{"inviteAdmin":{"path":"/hook","servicePort":1}}}},{"metadata":{"name":"redis"},"spec":{}}]}'
  out="$(jq -c "${JQ_HOOKS}" <<<"${bps}")"
  t "JQ_HOOKS: the nexus hooks, test blueprints left out" pass jq -e '.provision==[{"bp":"auth","path":"/users","port":8443,"setupPath":"/setup"}] and (.invite|length==1) and .invite[0].bp=="notification" and
    .status[0].path=="/users/status" and .secrets==[{"bp":"auth","name":"auth-jwt","key":"JWT_SECRET"}] and .mail==["notification"]' <<<"${out}"
  t "args_with_flag replaces the flag" pass test "$(args_with_flag '["--a=1","--gateway-address=x:443","--b"]' --gateway-address 127.0.0.1:1)" == '["--a=1","--b","--gateway-address=127.0.0.1:1"]'
  t "args_with_flag adds an absent flag" pass test "$(args_with_flag '["--a=1"]' --gateway-address y)" == '["--a=1","--gateway-address=y"]'
  t "args_with_flag leaves a flag that only starts alike" pass jq -e 'index("--gateway-address-x=1")' <<<"$(args_with_flag '["--gateway-address-x=1"]' --gateway-address y)"
  printf '%s\n' 'Forwarding from 127.0.0.1:41235 -> 8025' 'Forwarding from [::1]:41235 -> 8025' >"${d}/pf"
  t "pf_port reads kubectl's port-forward line" pass test "$(pf_port "${d}/pf")" == 41235
  t "pf_port on an error gives nothing" pass test -z "$(echo 'error: unable to forward' >"${d}/pf2"; pf_port "${d}/pf2")"
  t "users_row_ok on a pending admin with a 72h token" pass users_row_ok "1 workspace-admin pending true 259200 false 1" pending true false yes
  t "users_row_ok: two rows for the email" fail users_row_ok "2 workspace-admin pending true 259200 false 2" pending true false no
  t "users_row_ok: another user in the database" fail users_row_ok "1 workspace-admin pending true 259200 false 2" pending true false no
  t "users_row_ok: a 24h token" fail users_row_ok "1 workspace-admin pending true 86400 false 1" pending true false yes
  t "users_row_ok: active where pending is expected" fail users_row_ok "1 workspace-admin active false 259200 true 1" pending true - no
  t "users_row_ok: another role" fail users_row_ok "1 member pending true 259200 false 1" pending true false no
  t "users_row_ok: no row" fail users_row_ok "0 - - - - - 0" pending true false no
  out="$(debug_pod_json tenant-delta p img notification notification)"
  t "debug_pod_json: restricted, the service label, the serviceaccount, no app.kubernetes.io/name" pass jq -e --arg l "${SVC_LABEL}" '.metadata.labels[$l]=="notification" and
    (.metadata.labels|has("app.kubernetes.io/name")|not) and .spec.serviceAccountName=="notification" and .spec.securityContext.runAsNonRoot and
    .spec.containers[0].securityContext.capabilities.drop==["ALL"] and .spec.containers[0].securityContext.allowPrivilegeEscalation==false and .spec.automountServiceAccountToken==false' <<<"${out}"
  t "debug_pod_json: no label and the default serviceaccount" pass jq -e --arg l "${SVC_LABEL}" '(.metadata.labels|has($l)|not) and (.spec|has("serviceAccountName")|not)' <<<"$(debug_pod_json ns p img - -)"
  out="$(debug_pod_json tlm-system p img - - operator)"
  t "debug_pod_json operator: the operator pod label and a readiness gate nothing sets" pass jq -e --arg k "${OP_POD_LABEL_KEY}" --arg v "${OP_POD_LABEL_VALUE}" --arg g "${PROBE_GATE}" \
    '.metadata.labels[$k]==$v and .spec.readinessGates==[{conditionType:$g}]' <<<"${out}"
  t "debug_pod_json operator: labels are exactly the operator name label and the probe marker" pass jq -e --arg k "${OP_POD_LABEL_KEY}" --arg v "${OP_POD_LABEL_VALUE}" --arg p "${PROBE_LABEL}" \
    '.metadata.labels=={($k):$v,($p):"true"}' <<<"${out}"
  t "debug_pod_json operator: no pod-template-hash label" fail jq -e '.metadata.labels|has("pod-template-hash")' <<<"${out}"
  t "debug_pod_json operator: no label from the operator ReplicaSet selector beyond the name label" pass jq -e --arg k "${OP_POD_LABEL_KEY}" --arg p "${PROBE_LABEL}" \
    '[.metadata.labels|keys[]|select(.!=$k and .!=$p)]|length==0' <<<"$(debug_pod_json tlm-system p img notification notification operator)"
  t "debug_pod_json without operator: no operator label, no readiness gate" fail jq -e --arg k "${OP_POD_LABEL_KEY}" \
    '(.metadata.labels|has($k)) or (.spec|has("readinessGates"))' <<<"$(debug_pod_json tlm-system p img - -)"
  t "OP_POD_LABEL_KEY/VALUE split OP_SELECTOR" pass test "${OP_POD_LABEL_KEY}=${OP_POD_LABEL_VALUE}" == "${OP_SELECTOR}"
  t "blocked_ok: a timeout next to a passing control" pass blocked_ok "TCP_TIMEOUT" 0
  t "blocked_ok: a timeout without a passing control" fail blocked_ok "TCP_TIMEOUT" 1
  t "blocked_ok: a refused connect is not a block" fail blocked_ok "TCP_ERROR ConnectionRefusedError" 0
  t "blocked_ok: a connect is not a block" fail blocked_ok "TCP_CONNECTED" 0
  t "PROBE_CONNECT_S is at least 20s" pass test "${PROBE_CONNECT_S}" -ge 20
  t "PROBE_PY takes the connect limit as its 4th argument" pass grep -q '^TCP_ERROR' <<<"$(python3 -c "${PROBE_PY}" 127.0.0.1 1 tcp 0.5 2>&1)"
  t "SMTP_PY takes the connect limit as its 3rd argument" pass grep -q '^TCP_ERROR' <<<"$(python3 -c "${SMTP_PY}" 127.0.0.1 1 0.5 2>&1)"
  t "every probe exec in bs_netpol passes PROBE_CONNECT_S" pass test -z \
    "$(sed -n '/^bs_netpol()/,/^}/p' "${BASH_SOURCE[0]}" | grep -E 'exec .*(PROBE_PY|SMTP_PY)' | grep -v PROBE_CONNECT_S)"

  # bg_kubectl: the background PID is the binary's own, and stop_bg leaves nothing running.
  printf '#!/bin/sh\nexec sleep 37\n' >"${d}/fake-kubectl" && chmod 700 "${d}/fake-kubectl"
  KUBECTL_BIN="${d}/fake-kubectl" bg_kubectl "${d}/bg.out" -n x port-forward svc/y :1
  out="${BG_PID}"; sleep 0.3
  t "bg_kubectl: BG_PID is the started binary itself" pass test "$(ps -o comm= -p "${out}" 2>/dev/null)" == sleep
  stop_bg "${out}"
  t "stop_bg: nothing is left running" fail pgrep -f 'sleep 3[7]'
  t "stop_bg on an empty PID is a no-op" pass stop_bg ""
  t "SMTP_PY and FORM_PY compile" pass python3 -I -c 'import sys; [compile(s, "x", "exec") for s in sys.argv[1:]]' "${SMTP_PY}" "${FORM_PY}"
  t "SMTP_PY on a closed local port reports TCP_ERROR" pass grep -q '^TCP_ERROR' <<<"$(python3 -I -c "${SMTP_PY}" 127.0.0.1 1)"

  # Tempo spans.
  local tr
  tr='{"batches":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"auth"}},{"key":"tenant","value":{"stringValue":"delta"}}]},
    "scopeSpans":[{"spans":[{"name":"POST /users","attributes":[{"key":"outcome","value":{"stringValue":"created"}}]}]}]},
    {"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"tlm-gateway.envoy-gateway-system"}}]},
    "scopeSpans":[{"spans":[{"name":"ingress","attributes":[{"key":"http.url","value":{"stringValue":"https://delta.127.0.0.1.nip.io/setup?token='"${tok}"'"}},{"key":"http.status_code","value":{"intValue":"200"}}]}]}]}]}'
  t "span_with_tenant finds POST /users with the resource tenant" pass test -n "$(span_with_tenant 'POST /users' delta <<<"${tr}")"
  t "span_with_tenant: another tenant" fail test -n "$(span_with_tenant 'POST /users' kilo <<<"${tr}")"
  t "token_spans names the gateway span and the attribute" pass test "$(token_spans "${tok}" <<<"${tr}")" == 'tlm-gateway.envoy-gateway-system | ingress | http.url'
  t "token_spans finds nothing for another token" pass test -z "$(token_spans "${tok2}" <<<"${tr}")"
  t "JQ_GW_QUERY: a gateway span whose http.url keeps the query" pass test "$(jq -r --arg g tlm-gateway "${JQ_GW_QUERY}" <<<"${tr}")" == 'tlm-gateway.envoy-gateway-system | ingress'
  out="$(jq -c '.batches[1].scopeSpans[0].spans[0].attributes[0].value.stringValue="https://delta.127.0.0.1.nip.io/setup"' <<<"${tr}")"
  t "JQ_GW_QUERY: the query stripped" pass test -z "$(jq -r --arg g tlm-gateway "${JQ_GW_QUERY}" <<<"${out}")"
  t "JQ_GW_QUERY: a url.query attribute on a gateway span" pass test -n "$(jq -r --arg g tlm-gateway "${JQ_GW_QUERY}" <<<"$(jq -c '.batches[1].scopeSpans[0].spans[0].attributes+=[{"key":"url.query","value":{"stringValue":"x"}}]' <<<"${out}")")"
  t "JQ_GW_QUERY: a query on a non-gateway span isn't the gateway's" pass test -z "$(jq -r --arg g nope "${JQ_GW_QUERY}" <<<"${tr}")"
  local crd='{"spec":{"versions":[{"schema":{"openAPIV3Schema":{"x-kubernetes-validations":[{"rule":"!has(oldSelf.status) || !oldSelf.status.adminProvisioned || self.spec.admin == oldSelf.spec.admin","message":"spec.admin is immutable once the admin is provisioned"}],
    "properties":{"spec":{"properties":{"subdomain":{"x-kubernetes-validations":[{"rule":"self == oldSelf","message":"subdomain is immutable"}]}}}}}}}]}}'
  t "JQ_ADMIN_CEL_MSG: the spec.admin transition rule's message" pass test "$(jq -r "${JQ_ADMIN_CEL_MSG}" <<<"${crd}")" == 'spec.admin is immutable once the admin is provisioned'
  t "JQ_ADMIN_CEL_MSG: only the subdomain rule (not about admin)" pass test -z "$(jq -r "${JQ_ADMIN_CEL_MSG}" <<<"$(jq -c 'del(.spec.versions[0].schema.openAPIV3Schema["x-kubernetes-validations"])' <<<"${crd}")")"
  t "JQ_ADMIN_CEL_MSG: an admin rule without oldSelf is not a transition rule" pass test -z "$(jq -r "${JQ_ADMIN_CEL_MSG}" <<<"$(jq -c '.spec.versions[0].schema.openAPIV3Schema["x-kubernetes-validations"][0].rule="has(self.spec.admin)"' <<<"${crd}")")"
  t "forbidden_ok: 403 forbidden_client" pass forbidden_ok "HTTP 403 forbidden_client"
  t "forbidden_ok: 201 from the hook" fail forbidden_ok "HTTP 201 -"
  t "forbidden_ok: 403 for another reason" fail forbidden_ok "HTTP 403 forbidden"
  t "forbidden_ok: a timeout (policy first) is not the identity check" fail forbidden_ok "TCP_TIMEOUT"
  t "CLIENT_PY: a missing cert file is reported, not a crash" pass grep -q '^CERT_ERROR' <<<"$(python3 -c "${CLIENT_PY}" 127.0.0.1 1 /users "${d}/none.crt" "${d}/none.key" 0.5 2>&1)"
  out="$(ens_reserved_doc e2e-ens-st)"
  t "ens_reserved_doc: the control service first, then every reserved name" pass jq -e --arg c "${CLIENT_CERT_BP}" \
    '.spec.services==[$c,"tlm-anything","default","otel-collector"] and .spec.tenantName=="e2e-ens-st" and .metadata.name=="e2e-ens-st"' <<<"${out}"
  t "the reserved names are the three we probe" pass test "${RESERVED_NAMES[*]}" == "tlm-anything default otel-collector"
  t "OP_CLIENT_ID is the operator's Service DNS name in tlm-system" pass test "${OP_CLIENT_ID}" == tlm-tenant-operator.tlm-system.svc
  t "bootstrap 8 triggers by label by default (annotations don't pass the Tenant predicate)" pass test "${AC8_TRIGGER}" == label
  t "no check reads POST ${SETUP_PATH} timing" pass test -z "$(grep -nE 'time_total|time_starttransfer|%\{time' "${BASH_SOURCE[0]}" | grep -v 'no check reads')"

  # deny_either: the Status decides webhook or schema; the patterns must match the causes either way.
  local wst sst
  wst="$(jq -cn --arg m "admission webhook \"${WH_BLUEPRINT}\" denied the request: x" '{kind:"Status",status:"Failure",reason:"Invalid",message:$m,details:{causes:[{field:"metadata.name",message:"Invalid value: \"default\": the name is reserved"}]}}')"
  sst='{"kind":"Status","status":"Failure","reason":"Invalid","message":"x is invalid","details":{"causes":[{"field":"metadata.name","message":"Invalid value: \"default\": the name is reserved"}]}}'
  de() { (check() { echo "$2|$3"; }; user_view() { :; }; note() { :; }; api_request() { ST="${DE_ST}"; ST_RC="${DE_RC}"; }
    DE_ST="$1" DE_RC="$2" deny_either "bootstrap 57" case serviceblueprints f "${@:3}"); }
  t "deny_either: refused by the webhook with the reserved cause" pass test "$(de "${wst}" 1 're:reserved')" == "denied by blueprint: case|0"
  t "deny_either: refused by the schema with the reserved cause" pass grep -q '^denied by schema: case|0$' <<<"$(de "${sst}" 1 're:reserved')"
  t "deny_either: refused, but for another reason" fail grep -q '|0$' <<<"$(de "${wst}" 1 're:-tls')"
  t "deny_either: accepted" fail grep -q '|0$' <<<"$(de '{"kind":"ServiceBlueprint"}' 0 're:reserved')"
  unset -f de

  # Dashboards and the summary's file list.
  local nd="${NEXUS_DIR}/deploy/dashboards/nexus-services.json" td="${ROOT}/deploy/platform/observability/dashboards/tlm-onboarding.json"
  t "dashboards_ok on the shipped dashboards" pass dashboards_ok "${nd}" "${td}"
  t "dashboards_ok: the bootstrap row removed" fail dashboards_ok <(jq '.panels|=map(select(.id < 8))' "${nd}") "${td}"
  t "dashboards_ok: the onboarding duration panels removed" fail dashboards_ok "${nd}" <(jq '.panels|=map(select(.id != 3 and .id != 4))' "${td}")
  mkdir -p "${d}/evd"
  touch "${d}/evd/40-contract-fixtures.txt" "${d}/evd/53-operator.log" "${d}/evd/69-e2e-summary.txt" "${d}/evd/70-bootstrap-setup.txt" "${d}/evd/87-teardown.txt" "${d}/evd/notes.md"
  t "evidence_files: tenant and bootstrap files, without the summary" pass test "$(cd "${d}/evd" && evidence_files | tr '\n' ' ')" == '40-contract-fixtures.txt 53-operator.log 70-bootstrap-setup.txt 87-teardown.txt '

  # secret_fp against a stub kubectl: the value never comes out, its length and hash do.
  local v64 sha
  v64="$(printf '%s' "${tok}" | base64 -w0)"
  sha="$(printf '%s' "${tok}" | sha256sum | cut -d' ' -f1)"
  kubectl() { jq -n --arg v "${v64}" '{metadata:{uid:"S1",resourceVersion:"7",creationTimestamp:"2026-12-13T10:00:00Z"},type:"Opaque",data:{JWT_SECRET:$v}}'; }
  out="$(secret_fp tenant-delta auth-jwt JWT_SECRET)"
  t "secret_fp: keys, 43 bytes, base64url and the SHA-256" pass test "${out}" == "uid=S1 rv=7 created=2026-12-13T10:00:00Z type=Opaque keys=JWT_SECRET bytes=43 alphabet=base64url sha256 ${sha}"
  t "secret_fp never prints the value or its base64" fail grep -qF -e "${tok}" -e "${v64}" <<<"${out}"
  t "fp_field and fp_sha read it back" pass test "$(fp_field "${out}" uid) $(fp_field "${out}" bytes) $(fp_sha "${out}")" == "S1 43 ${sha}"
  kubectl() { echo 'Error from server (NotFound)' >&2; return 1; }
  t "secret_fp on a missing Secret" fail secret_fp tenant-delta auth-jwt JWT_SECRET
  unset -f kubectl

  # bs_cleanup: background processes die, the operator's arguments and Mailpit's replicas come back, probe pods go.
  local klog="${d}/k.log" pids p alive=0
  : >"${klog}"
  kubectl() { echo "$*" >>"${TMP}/st8/k.log"; [[ "$*" == *"-o json"* ]] && echo '{"spec":{"template":{"spec":{"containers":[{"name":"x"},{"name":"manager"}]}}}}'; return 0; }
  touch "${TMP}/bs_watch.on"
  (while [[ -e "${TMP}/bs_watch.on" ]]; do sleep 30 & wait $!; done) & BS_WATCH_PID=$!
  sleep 30 & MP_PF_PID=$!
  pids="${BS_WATCH_PID} ${MP_PF_PID}"
  echo '["--a=1"]' >"${OP_ARGS_BACKUP}"
  GATEWAY_PATCHED=1 MAIL_SCALED_DOWN=1 MAIL_REPLICAS=1 DEBUG_PODS=(tenant-delta/e2e-mp-auth tlm-system/e2e-mp-tlm-system)
  bs_cleanup 2>/dev/null
  unset -f kubectl
  for p in ${pids}; do kill -0 "${p}" 2>/dev/null && alive=1; done
  t "bs_cleanup: the watch and the port-forward are gone" pass test "${alive}" -eq 0
  t "bs_cleanup: the operator's arguments are put back, on the manager container" pass grep -q 'containers/1/args","value":\["--a=1"\]' "${klog}"
  t "bs_cleanup: Mailpit is scaled back" pass grep -q "scale deploy/${MAIL_DEPLOY} --replicas=1" "${klog}"
  t "bs_cleanup: the probe pods are deleted" pass test "$(grep -c 'delete pod e2e-mp-' "${klog}")" -eq 2
  t "bs_cleanup: state reset" pass test "${GATEWAY_PATCHED}${MAIL_SCALED_DOWN}${#DEBUG_PODS[@]}${BS_WATCH_PID}${MP_PF_PID}" == 000
  : >"${klog}"
  kubectl() { echo "$*" >>"${TMP}/st8/k.log"; return 0; }
  bs_cleanup 2>/dev/null
  unset -f kubectl
  t "bs_cleanup with nothing to undo touches nothing" fail grep -q . "${klog}"
  rm -f "${OP_ARGS_BACKUP}"

  # JQ_INCREASE: calls after <since> (100), over every series, from raw samples. m() builds a matrix answer from
  # "<pod>:<t>=<v>,<t>=<v>" arguments.
  m() { local a; for a in "$@"; do jq -cn --arg a "${a}" '{metric:{pod:($a|split(":")[0])},
      values:[($a|split(":")[1]|split(","))[]|split("=")|[(.[0]|tonumber),.[1]]]}'; done |
    jq -sc '{status:"success",data:{resultType:"matrix",result:.}}'; }
  inc() { jq -r --argjson since 100 "${JQ_INCREASE}" <<<"$1"; }
  t "JQ_INCREASE: a counter that stays 1 -> 1 is no call" pass test "$(inc "$(m 'a:90=1,120=1,150=1')")" == 0
  t "JQ_INCREASE: a real call 1 -> 2 is one" pass test "$(inc "$(m 'a:90=1,120=2')")" == 1
  t "JQ_INCREASE: a pod deleted after the baseline (2, then gone) and its new pod at 0 is no call" pass \
    test "$(inc "$(m 'a:90=2,120=2' 'b:150=0,180=0')")" == 0
  t "JQ_INCREASE: the new pod's first sample 1 is a call (increase() would drop it)" pass test "$(inc "$(m 'a:90=2' 'b:150=1')")" == 1
  t "JQ_INCREASE: a restart in place 2 -> 0 is no call" pass test "$(inc "$(m 'a:90=2,120=0,150=0')")" == 0
  t "JQ_INCREASE: a restart in place 2 -> 0 -> 1 is one call" pass test "$(inc "$(m 'a:90=2,120=0,150=1')")" == 1
  t "JQ_INCREASE: a reset straight to 1 (2 -> 1) is one call" pass test "$(inc "$(m 'a:90=2,120=1')")" == 1
  t "JQ_INCREASE: calls on two pods add up" pass test "$(inc "$(m 'a:90=1,120=2' 'b:90=0,150=3')")" == 4
  t "JQ_INCREASE: samples before the baseline do not count" pass test "$(inc "$(m 'a:30=0,60=5,90=7,120=7')")" == 0
  t "JQ_INCREASE: no series is 0" pass test "$(inc "$(m)")" == 0
  t "JQ_INCREASE: a failed query is an error, never 0" fail inc '{"status":"error","error":"x"}'
  t "JQ_INCREASE: an instant vector (sum(...) by mistake) is an error" fail inc '{"status":"success","data":{"resultType":"vector","result":[]}}'
  unset -f m inc
  t "http_sel: the series selector, no sum" pass test "$(http_sel delta POST /users 201)" == 'http_requests_total{tenant="delta",method="POST",route="/users",code=~"201"}'
  t "http_sel: another metric" pass test "$(http_sel delta GET /setup "" http_request_duration_seconds_count)" == 'http_request_duration_seconds_count{tenant="delta",method="GET",route="/setup"}'

  # bs_select_steps: the requested steps and what they need, always 72 and 87.
  local saved_steps="${BS_STEPS}" sel
  sel() { bs_select_steps "$1" >/dev/null 2>&1 && tr ' ' '\n' <<<"${BS_STEPS}" | grep . | sort -n | tr '\n' ' '; }
  t "bs_select_steps 75: the fixtures and teardown only" pass test "$(sel 75)" == "72 75 87 "
  t "bs_select_steps 74: the email first (the link)" pass test "$(sel 74)" == "72 73 74 87 "
  t "bs_select_steps 83: every step whose counters it reads" pass test "$(sel 83)" == "72 73 74 76 77 78 83 87 "
  t "bs_select_steps for a rerun of the mail steps" pass test "$(sel 72,74,75,77,78,83)" == "72 73 74 75 76 77 78 83 87 "
  t "bs_select_steps 80: hotel comes from 77" pass test "$(sel 80)" == "72 77 80 87 "
  t "bs_select_steps on an unknown step" fail bs_select_steps 99
  t "bs_select_steps on nothing" fail bs_select_steps ""
  BS_STEPS=" 72 75 87 "
  t "bs_step_on 75 when selected" pass bs_step_on 75
  t "bs_step_on 74 when not selected" fail bs_step_on 74
  BS_STEPS=""
  t "bs_step_on: every step on a full run" pass bs_step_on 86
  BS_STEPS="${saved_steps}"
  unset -f sel

  # evidence_files: the e2e's own files only, not the 9x step files other runs write.
  mkdir -p "${d}/ef" && (cd "${d}/ef" && touch 42-gateway-traffic.txt 69-e2e-summary.txt 74-setup-link.txt 89-x.txt 96-nexus-static.txt \
    98-tenant-e2e.txt 53-operator.log 65-httproute.watch 28-nexus-make-test-lint.txt)
  t "evidence_files: 40 to 89, the operator log and the HTTPRoute watch; not 69, 9x or 2x" pass \
    test "$(cd "${d}/ef" && evidence_files | sort | tr '\n' ' ')" == "42-gateway-traffic.txt 53-operator.log 65-httproute.watch 74-setup-link.txt 89-x.txt "
  mkdir -p "${d}/ext" && (cd "${d}/ext" && touch 50-test-blueprints.txt 52-cast-hygiene.txt \
    53-gif-meta.txt 53-operator.log 70-nexus-unit-pe.txt 71-store-contract.txt 72-contract-test.txt 73-jwt-vectors-sse.txt 74-app-flow.txt \
    77-deps.txt 78-default-catalog-unchanged.txt 79-app-hygiene.txt)
  t "evidence_files: not the cast checks and service runs other tools write" pass \
    test "$(cd "${d}/ext" && evidence_files | sort | tr '\n' ' ')" == "50-test-blueprints.txt 53-operator.log 74-app-flow.txt 79-app-hygiene.txt "

  bs_mutation_check
  BS_VALUES="${saved_values}" BS_RUN_ID="${saved_run}"
  rm -rf "${d}"
  : "${f:-}${tok2:-}"
}

# bs_mutation_check: each mutant is a plausible bug in a helper; the cases above must catch it.
bs_mutation_check() {
  local killed tok='abcdefghijklmnopqrstuvwxyzABCDEFGHIJ0123456' tok2='ZYXWVUTSRQPONMLKJIHGFEDCBAzyxwvutsrqponm_-9' h=delta.127.0.0.1.nip.io d="${TMP}/st8"
  killed="$(
    bs_redact() { redact_pii; }   # mutant: the registry is never read, so the token leaks
    grep -qF "${tok}" <<<"$(bs_redact <<<"x ${tok}")" && echo killed
  )"
  t "mutant bs_redact (registry ignored) leaks the token and is caught" pass test "${killed}" == killed
  killed="$(
    bs_redact() { local v; v="$(cut -f2 "${BS_VALUES}" | head -1)"; sed "s/${v}/<x>/"; }   # mutant: first occurrence only
    grep -qF "${tok}" <<<"$(bs_redact <<<"${tok} ${tok}")" && echo killed
  )"
  t "mutant bs_redact (first occurrence only) is caught by the two-occurrence case" pass test "${killed}" == killed
  killed="$(
    tok_show() { printf '%s...(%s)' "${1:0:8}" "${#1}"; }   # mutant: 8 characters
    grep -qF "${tok:0:7}" <<<"$(tok_show "${tok}")" && echo killed
  )"
  t "mutant tok_show (8 characters) is caught" pass test "${killed}" == killed
  killed="$(
    leak_scan() { grep -nHiF -f <(cut -f2 "${BS_VALUES}") -- "$@" | cut -d: -f1,2; }   # mutant: names as substrings
    grep -q 'log:5' <<<"$(leak_scan "${d}/log")" && echo killed
  )"
  t "mutant leak_scan (names as substrings) flags 'metadata' and is caught" pass test "${killed}" == killed
  killed="$(
    link_from_text() { grep -oE -- "$(setup_link_re "$1" "$2")" | head -1; }   # mutant: the first link wins
    test -n "$(link_from_text "${h}" /setup <<<"https://${h}/setup?token=${tok} https://${h}/setup?token=${tok2}")" && echo killed
  )"
  t "mutant link_from_text (first link wins) is caught by the two-links case" pass test "${killed}" == killed
  killed="$(
    JQ_SEARCH_COUNT='[.messages[]?|select(any(.To[]?; .Address==$a))]|length'   # mutant: filter To ourselves
    test "$(jq -r --arg a delta-admin-st@example.com "${JQ_SEARCH_COUNT}" <<<'{"messages_count":1,"messages":[{"ID":"1","To":null}]}')" != 1 && echo killed
  )"
  t "mutant JQ_SEARCH_COUNT (filters To, which can be null) undercounts and is caught" pass test "${killed}" == killed
  killed="$(
    csp_ok() { [[ "$1" == *"default-src 'none'"* ]]; }   # mutant: any policy starting from default-src 'none'
    hd_mut "s/default-src 'none'/default-src 'none'; script-src 'self'/" && echo killed
  )"
  t "mutant csp_ok (default-src 'none' anywhere) accepts scripts and is caught" pass test "${killed}" == killed
  killed="$(
    tl_resend_one_write() { awk -v t="$1" -v r="$2" '$1 == t && index($0, "resend=" r) { f = 1 } END { exit !f }' "$3"; }   # mutant: only that it was handled
    tl_resend_one_write delta r1 <(printf '%s\n' 'delta rv=6 inv=true resend=-' 'delta rv=7 inv=true resend=r1') && echo killed
  )"
  t "mutant tl_resend_one_write (handled at all) is caught by the two-writes case" pass test "${killed}" == killed
  killed="$(
    users_row_ok() { local c role st hn; read -r c role st hn _ <<<"$1"; [[ "${st}" == "$2" && "${hn}" == "$3" ]]; }   # mutant: no count
    users_row_ok "2 workspace-admin pending true 259200 false 2" pending true false no && echo killed
  )"
  t "mutant users_row_ok (count ignored) is caught by the two-rows case" pass test "${killed}" == killed
  killed="$(
    JQ_EGRESS_NP='.spec.policyTypes==["Egress"]'   # mutant: only the policy type
    jq -e --arg label x --argjson svcs '[]' --arg mailns m --arg port 1 "${JQ_EGRESS_NP}" <<<'{"spec":{"policyTypes":["Egress"],"egress":[{}]}}' >/dev/null && echo killed
  )"
  t "mutant JQ_EGRESS_NP (type only) accepts an open egress and is caught" pass test "${killed}" == killed
  mkdir -p "${d}/mev" && printf 'a %s\n' "${tok}" >"${d}/mev/53-operator.log"
  killed="$(
    bs_scrub() { :; }   # mutant: the scrub does nothing, so the token stays on disk
    out="$(cd "${d}/mev" && check() { echo "$1|$3"; }; note() { :; }; EV=/dev/null EVIDENCE_DIR="${d}/mev" BOOTSTRAP_RAN=1 bs_summary_checks)"
    [[ "$(sed -n 2p <<<"${out}")" != "hygiene|0" ]] && echo killed
  )"
  t "mutant bs_scrub (no-op) leaves the token and is caught by the second hygiene check" pass test "${killed}" == killed
  killed="$(
    JQ_GEN_ENV='length==1 and (.[0].valueFrom.secretKeyRef|.name==$s and .key==$k)'   # mutant: a literal value is not looked at
    jq -e --arg s auth-jwt --arg k JWT_SECRET "${JQ_GEN_ENV}" <<<'[{"name":"JWT_SECRET","value":"x","valueFrom":{"secretKeyRef":{"name":"auth-jwt","key":"JWT_SECRET"}}}]' >/dev/null && echo killed
  )"
  t "mutant JQ_GEN_ENV (literal value ignored) accepts a literal and is caught" pass test "${killed}" == killed
  killed="$(
    blocked_ok() { [[ "$1" == *TCP_TIMEOUT* ]]; }   # mutant: the control is not looked at
    blocked_ok TCP_TIMEOUT 1 && echo killed
  )"
  t "mutant blocked_ok (no positive control needed) is caught" pass test "${killed}" == killed
  killed="$(
    JQ_GW_QUERY="${JQ_SPANS}"' | select(.service|startswith($g)) | select(.attrs|has("url.query")) | "\(.service) | \(.name)"'   # mutant: url.query only
    tr='{"batches":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"tlm-gateway.x"}}]},"scopeSpans":[{"spans":[{"name":"ingress","attributes":[{"key":"http.url","value":{"stringValue":"https://h/setup?token=x"}}]}]}]}]}'
    [[ -z "$(jq -r --arg g tlm-gateway "${JQ_GW_QUERY}" <<<"${tr}")" ]] && echo killed
  )"
  t "mutant JQ_GW_QUERY (url.query only) misses a query left in http.url and is caught" pass test "${killed}" == killed
  killed="$(
    forbidden_ok() { [[ "$1" == "HTTP 403"* ]]; }   # mutant: any 403
    forbidden_ok "HTTP 403 forbidden" && echo killed
  )"
  t "mutant forbidden_ok (any 403) is caught" pass test "${killed}" == killed
  killed="$(
    fk() { "${d}/fake-kubectl"; }   # mutant: the old way, a shell function in the background
    fk >/dev/null 2>&1 & pid=$!
    sleep 0.3; kill "${pid}" 2>/dev/null; wait "${pid}" 2>/dev/null; sleep 0.2
    pgrep -f 'sleep 3[7]' >/dev/null && echo killed
    pkill -f 'sleep 3[7]' 2>/dev/null
  )"
  t "mutant: killing a backgrounded function's PID leaves the binary running, which bg_kubectl avoids" pass test "${killed}" == killed
}
