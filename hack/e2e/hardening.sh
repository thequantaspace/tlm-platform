# shellcheck shell=bash
# Copyright 2026 The TLM Authors
# SPDX-License-Identifier: Apache-2.0
#
# The "hardening" group of hack/tenant-e2e.sh (hardening 1 to 3): the bootstrap under failure. h1 sends one
# welcome key to each notification replica and takes Redis down (dedupe, 503 store_unavailable, no lost email);
# h2 resends an invitation and restarts the operator right after (invitationSentAt keeps the poll interval), then
# activates the admin; h3 checks that CoreDNS answers localdomain itself and that every welcome send is fast.
# tenant-e2e.sh sources this file after bootstrap.sh and uses its helpers (bs_redact, bs_note, mail_count,
# read_welcome, setup_get, setup_post, prom_increase, tempo_count, ...), so nothing here runs on its own.
#
#   hardening              every step: h0 (setup), h1, h2, h3, h9 (teardown)
#   hardening:<step,...>   only those of h1, h2, h3; h0 and h9 always run (hd_select_steps)
#
# The group runs after bootstrap and uses its own Tenant (HD_TENANT), labelled HD_LABEL and not BS_LABEL, so the
# bootstrap's clean slate, status watch and timeline never see it and it never touches the bootstrap Tenants. h0 deletes
# a leftover HD_TENANT from an earlier run; h9 deletes it the way bs_teardown deletes the case Tenants.
#
# Hygiene, on top of bootstrap.sh's (every value we must not show is registered in BS_VALUES and every evidence
# line goes through bs_redact):
# - The internal mTLS client is the operator's own client certificate, mounted from its Secret into a probe pod in
#   tlm-system that carries the operator's pod label and never turns Ready (debug_pod_json's operator form). The key
#   never leaves the cluster: we never read that Secret, we only name it in the pod's volume.
# - The welcome bodies we send name run-generated addresses at example.com and a made-up token, all registered.
# - Every cluster change (the probe pod, Redis and its Helm operator scaled to 0) is undone by hd_cleanup from the
#   EXIT trap.

# ---------------------------------------------------------------------------------------------------
# The contract we test against: the names notification, Redis, CoreDNS and the Tenant status use.
# Each one can be overridden from the environment once their reports pin the details.

HD_WELCOME_SENT="${E2E_H_WELCOME_SENT:-202 sent}"                 # first send of a key: <code> <status>
HD_WELCOME_DUP="${E2E_H_WELCOME_DUP:-200 duplicate}"              # the key already sent (or in flight, then sent)
HD_STORE_DOWN="${E2E_H_STORE_DOWN:-503 store_unavailable}"        # Redis unreachable: <code> <error>
HD_IN_FLIGHT="${E2E_H_IN_FLIGHT:-503 in_flight}"                  # still in flight after the 5s wait (never 409)
HD_REDIS_KEY_PREFIX="${E2E_H_REDIS_KEY_PREFIX:-notification:welcome:}"   # + the raw Idempotency-Key; value in-flight|sent
HD_REDIS_CLI=(redis-cli --tls --cert /tls/tls.crt --key /tls/tls.key --cacert /tls/ca.crt -h 127.0.0.1 --tls-expected-peer-name redis)   # in redis-0, REDISCLI_AUTH set
HD_NOTIF_SNI="${E2E_H_NOTIFICATION_SNI:-notification}"            # the serving cert's SAN; we dial the pod IP with this name
HD_STORE_DOWN_MSG_RE="${E2E_H_STORE_DOWN_MSG_RE:-store_unavailable|status 503}"   # in the AdminProvisioned message
HD_NOTIF_PORT="${E2E_H_NOTIFICATION_PORT:-8443}"                  # notification's container port for POST /welcome
HD_REDIS_STS="${E2E_H_REDIS_STS:-redis}"                          # the redis chart's StatefulSet in tenant-<t>
HD_REDIS_SELECTOR="${E2E_H_REDIS_SELECTOR:-app.kubernetes.io/name=redis}"
HD_REDIS_OPERATOR="${E2E_H_REDIS_OPERATOR:-nexus-redis-operator}" # in NEXUS_OPERATORS_NS; it would undo the scale
HD_SENT_AT=invitationSentAt                                       # Tenant status field (metav1.Time), h2
HD_OP_CLIENT_VOLUME="${E2E_H_OP_CLIENT_VOLUME:-client-cert}"      # the operator Deployment's client-cert volume
HD_NX_LIMIT_MS="${E2E_H_DNS_LIMIT_MS:-1000}"                      # h3: each lookup answers within this
HD_SEND_LIMIT_S="${E2E_H_SEND_LIMIT_S:-2}"                        # h3: every welcome send within this
HD_H2_MIN_AGE="${E2E_H2_MIN_AGE_SECONDS:-900}"   # h2: AdminProvisioned at least this old before the resend, so the
                                                 # fallback (age/10, here >= 90s) can't pass the 60s check

HD_TENANT=lima
HD_LABEL=e2e.tlm.quantaspace.com/hardening
BS_FIRST[${HD_TENANT}]=Thaddeus BS_LAST[${HD_TENANT}]=Moorcroft
PII_NAMES="${PII_NAMES}|Thaddeus|Moorcroft"
# subscription, for two notification replicas; redis stays on (notification dependsOn it), the rest goes.
HD_FEATURES='{"messaging":{"enabled":false},"realtime-gateway":{"enabled":false},"workspace":{"enabled":false}}'
HD_CLIENT_POD=e2e-h1-operator-client
HD_CLIENT_DIR=/etc/e2e-operator-client

HARDENING_RAN=0
HD_STEPS=""        # empty: every step; else " h1 h3 " from hd_select_steps
HD_T0=0 HD_BACK_T=0
HD_REDIS_DOWN=0 HD_REDIS_STS_REPLICAS="" HD_REDIS_OP_REPLICAS=""
HD_FAKE_TOKEN=""
HD_MAIL_IDS=""     # Mailpit IDs to the admin of HD_TENANT we have read, space-separated

# ---------------------------------------------------------------------------------------------------
# Pure helpers (covered by --self-test)

# hd_select_steps <step,...>: the requested steps of h1 h2 h3. Fails on anything else.
hd_select_steps() {
  local want=() s sel=" "
  IFS=', ' read -r -a want <<<"$1"
  [[ ${#want[@]} -gt 0 ]] || { echo "hardening: name at least one step (h1, h2, h3)" >&2; return 1; }
  for s in "${want[@]}"; do
    [[ " h1 h2 h3 " == *" ${s} "* ]] || { echo "hardening: no step ${s}; steps: h1 h2 h3 (h0 and h9 always run)" >&2; return 1; }
    [[ "${sel}" == *" ${s} "* ]] || sel+="${s} "
  done
  HD_STEPS="${sel}"
}
hd_step_on() { [[ -z "${HD_STEPS}" || "${HD_STEPS}" == *" $1 "* ]]; }

# hd_tenant_doc <name>: the bootstrap Tenant document with HD_LABEL in place of BS_LABEL, on subscription.
hd_tenant_doc() {
  bs_tenant_doc "$1" subscription "${HD_FEATURES}" | jq -c --arg m "${BS_LABEL}" --arg h "${HD_LABEL}" '.metadata.labels |= (del(.[$m]) + {($h):"true"})'
}

hd_address() { printf '%s-dedupe-%s-%s@example.com' "${HD_TENANT}" "$1" "${BS_RUN_ID:-run}"; }   # <a|b>

# hd_welcome_body <email> <tenant URL> <made-up token>: the inviteAdmin body (nexus docs/notification.md).
hd_welcome_body() {
  jq -cn --arg e "$1" --arg u "$2" --arg tok "$3" --arg f "${BS_FIRST[${HD_TENANT}]}" --arg l "${BS_LAST[${HD_TENANT}]}" \
    --arg x "$(date -u -d '+72 hours' +%FT%TZ)" '{email:$e,firstName:$f,lastName:$l,tenantURL:$u,setupURL:($u + "/setup?token=" + $tok),expiresAt:$x}'
}

# welcome_results_are <WELCOME_PY output> <sent> <duplicates> <store down>: exactly that many answers of each kind
# (HD_WELCOME_SENT, HD_WELCOME_DUP, HD_STORE_DOWN) and no other answer.
welcome_results_are() {
  awk -v s="${HD_WELCOME_SENT}" -v d="${HD_WELCOME_DUP}" -v u="${HD_STORE_DOWN}" -v ws="$2" -v wd="$3" -v wu="$4" '
    $1 == "R" { a = $4 " " $5; if (a == s) ns++; else if (a == d) nd++; else if (a == u) nu++; else bad++ }
    END { exit !(ns + nd + nu + bad > 0 && ns + 0 == ws && nd + 0 == wd && nu + 0 == wu && bad + 0 == 0) }' <<<"$1"
}

# dns_line_ok <DNS_PY output> <name> <RESOLVED|NXDOMAIN> <limit ms>: that name got that answer within the limit.
dns_line_ok() {
  awk -v n="$2" -v r="$3" -v lim="$4" '$1 == "D" && $2 == n { seen = 1; ok = ($3 == r && $4 ~ /^[0-9]+$/ && $4 + 0 < lim + 0) } END { exit !(seen && ok) }' <<<"$1"
}

# hist_bound <limit seconds> <le ...>: the largest finite bucket bound at or under the limit, as Prometheus spells it
# ("1.0"). A bound under the limit is stricter than the limit, never looser. Fails when no bucket is that small.
hist_bound() {
  local lim="$1"
  shift
  printf '%s\n' "$@" | awk -v lim="${lim}" '$1 ~ /^[0-9.e+-]+$/ && ($1 + 0) <= lim + 0 { if (!f || $1 + 0 > best) { best = $1 + 0; s = $1; f = 1 } }
    END { if (!f) exit 1; print s }'
}

# poll_every <age seconds>: the operator's poll interval for that age, clamp(age/10, 30s, 10m).
poll_every() { awk -v a="$1" 'BEGIN { p = a / 10; if (p < 30) p = 30; if (p > 600) p = 600; printf "%d\n", p }'; }

# WELCOME_PY key cert key limit_s path sni host:port ...: one POST <path> per target (a pod IP) with the same
# Idempotency-Key and the body from stdin, over mTLS with the given client cert. SNI and Host are <sni>, the serving
# cert's SAN, as curl --resolve notification:8443:<pod IP> would send them; the server cert itself is not verified. Every connection
# is set up first, then all requests go at once. Prints "R <i> HTTP <code> <status|error|-> <ms>" per target, never
# the body.
WELCOME_PY='import json, socket, ssl, sys, threading, time
key, cert, keyf, limit, path, sni = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4]), sys.argv[5], sys.argv[6]
targets = sys.argv[7:]
body = sys.stdin.buffer.read()
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
ctx.load_cert_chain(cert, keyf)
barrier = threading.Barrier(len(targets))
out = [None] * len(targets)
def one(i, target):
    host, port = target.rsplit(":", 1)
    conn = None
    try:
        conn = ctx.wrap_socket(socket.create_connection((host, int(port)), timeout=limit), server_hostname=sni)
    except (OSError, ssl.SSLError) as e:
        out[i] = "CONNECT_FAILED %s - 0" % type(e).__name__
        barrier.abort()
        return
    try:
        barrier.wait(timeout=limit)
    except threading.BrokenBarrierError:
        pass
    req = ("POST %s HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nIdempotency-Key: %s\r\n"
           "Content-Length: %d\r\nConnection: close\r\n\r\n" % (path, sni, key, len(body))).encode() + body
    t0 = time.monotonic()
    data = b""
    try:
        conn.sendall(req)
        while True:
            chunk = conn.recv(4096)
            if not chunk:
                break
            data += chunk
    except (OSError, ssl.SSLError) as e:
        out[i] = "FAILED %s - %d" % (type(e).__name__, (time.monotonic() - t0) * 1000)
        return
    ms = int((time.monotonic() - t0) * 1000)
    head, _, rest = data.partition(b"\r\n\r\n")
    code = head.split(b" ")[1].decode() if head.startswith(b"HTTP/") else "-"
    try:
        j = json.loads(rest.decode())
        what = j.get("status") or j.get("error") or "-"
    except ValueError:
        what = "-"
    out[i] = "HTTP %s %s %d" % (code, what, ms)
threads = [threading.Thread(target=one, args=(i, t)) for i, t in enumerate(targets)]
for th in threads:
    th.start()
for th in threads:
    th.join()
for i, line in enumerate(out):
    print("R", i, line)'

# DNS_PY name ...: one getaddrinfo per name, as the app does it (the pod's resolv.conf, search list and ndots).
# Prints "D <name> RESOLVED|NXDOMAIN|EAI_AGAIN|GAI_<n> <ms>".
DNS_PY='import socket, sys, time
codes = {socket.EAI_NONAME: "NXDOMAIN", socket.EAI_AGAIN: "EAI_AGAIN"}
if hasattr(socket, "EAI_NODATA"):
    codes[socket.EAI_NODATA] = "NXDOMAIN"
for name in sys.argv[1:]:
    t0 = time.monotonic()
    try:
        socket.getaddrinfo(name, None, proto=socket.IPPROTO_TCP)
        r = "RESOLVED"
    except socket.gaierror as e:
        r = codes.get(e.errno, "GAI_%s" % e.errno)
    print("D", name, r, int((time.monotonic() - t0) * 1000))'

# ---------------------------------------------------------------------------------------------------
# Cluster helpers

hd_notif_pods() { # <tenant> [all]: "<name> <pod IP>" of its notification pods, Ready ones unless "all" (Running)
  local f='select(.status.phase=="Running" and .metadata.deletionTimestamp==null)'
  [[ "${2:-}" == all ]] || f+='|select([.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1)'
  k -n "tenant-$1" get pods -l "app.kubernetes.io/name=${HOOK_INVITE_BP}" -o json 2>/dev/null | jq -r ".items[]|${f}|\"\(.metadata.name) \(.status.podIP)\""
}

# hd_client_pod: the operator-labelled probe pod in tlm-system with the operator's client certificate mounted.
hd_client_pod() {
  local img secret d
  img="$(k -n "tenant-${HD_TENANT}" get deploy "${HOOK_INVITE_BP}" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  secret="$(k -n "${OP_NS}" get deploy "${OP_DEPLOY}" -o json | jq -r --arg v "${HD_OP_CLIENT_VOLUME}" '.spec.template.spec.volumes[]?|select(.name==$v)|.secret.secretName // empty')"
  [[ -n "${img}" && -n "${secret}" ]] || { note "  no image (${img:-none}) or client Secret (${secret:-none})"; return 1; }
  d="$(debug_pod_json "${OP_NS}" "${HD_CLIENT_POD}" "${img}" - - operator | jq -c --arg s "${secret}" --arg dir "${HD_CLIENT_DIR}" '
    .spec.securityContext.fsGroup=65532
    | .spec.volumes=[{name:"client",secret:{secretName:$s,defaultMode:288}}]
    | .spec.containers[0].volumeMounts=[{name:"client",mountPath:$dir,readOnly:true}]')"
  DEBUG_PODS+=("${OP_NS}/${HD_CLIENT_POD}")
  printf '# manifest: %s\n' "${d}" >>"${EV}"
  note "\$ k -n ${OP_NS} create pod ${HD_CLIENT_POD} (${OP_SELECTOR}, never Ready; Secret ${secret} mounted at ${HD_CLIENT_DIR}, never read by us)"
  printf '%s\n' "${d}" | k create -f - >/dev/null 2>"${TMP}/hd-pod.err" || { note "  $(head -c 300 "${TMP}/hd-pod.err" | tr '\n' ' ')"; return 1; }
  probe_pod_wait "${OP_NS}" "${HD_CLIENT_POD}" operator
}
hd_client_pod_delete() { cmd "k -n ${OP_NS} delete pod ${HD_CLIENT_POD} --grace-period=0 --wait=true --ignore-not-found"; }

# hd_post <key> <email> <host:port ...>: WELCOME_PY from the client pod; prints its lines. Recorded without the body.
hd_post() {
  local key="$1" email="$2" body
  shift 2
  body="$(hd_welcome_body "${email}" "$(tenant_url "${HD_TENANT}")" "${HD_FAKE_TOKEN}")"
  printf '$ %s\n' "hd_welcome_body <address> <tenant URL> <made-up token> | k -n ${OP_NS} exec -i ${HD_CLIENT_POD} -- python3 -c \"\$WELCOME_PY\" ${key} ${HD_CLIENT_DIR}/tls.crt ${HD_CLIENT_DIR}/tls.key 20 ${HOOK_INVITE_PATH} ${HD_NOTIF_SNI} $*" | bs_redact >>"${EV}"
  printf '%s' "${body}" | k -n "${OP_NS}" exec -i "${HD_CLIENT_POD}" -- python3 -c "${WELCOME_PY}" "${key}" \
    "${HD_CLIENT_DIR}/tls.crt" "${HD_CLIENT_DIR}/tls.key" 20 "${HOOK_INVITE_PATH}" "${HD_NOTIF_SNI}" "$@" 2>&1 | bs_redact | tee -a "${EV}"
}

hd_sent_at() { tenant_json "$1" | jq -r --arg f "${HD_SENT_AT}" '.status[$f] // ""'; }

# hd_new_mail <tenant>: the ID of a message to its admin we have not read yet, or nothing.
hd_new_mail() { mail_ids "$(bs_admin_email "$1")" | grep -vxF -f <(tr ' ' '\n' <<<"${HD_MAIL_IDS}" | grep .) | head -1; }
hd_read_new_mail() { # <tenant>: reads and checks the newest unread message (read_welcome)
  local id
  id="$(hd_new_mail "$1")"
  [[ -n "${id}" ]] || { note "  no unread message"; return 1; }
  HD_MAIL_IDS+="${id} "
  read_welcome "$1" "${id}"
}

hd_redis_down() { # <tenant>: the redis Helm operator to 0 (it would undo the scale, also
                  # while it still terminates, so we wait until its pod is gone), then the StatefulSet to 0
  local ns="tenant-$1"
  HD_REDIS_OP_REPLICAS="$(k -n "${NEXUS_OPERATORS_NS}" get deploy "${HD_REDIS_OPERATOR}" -o jsonpath='{.spec.replicas}')"
  HD_REDIS_STS_REPLICAS="$(k -n "${ns}" get sts "${HD_REDIS_STS}" -o jsonpath='{.spec.replicas}')"
  [[ "${HD_REDIS_OP_REPLICAS}" =~ ^[0-9]+$ && "${HD_REDIS_STS_REPLICAS}" =~ ^[1-9][0-9]*$ ]] || return 1
  HD_REDIS_DOWN=1
  cmd "k -n ${NEXUS_OPERATORS_NS} scale deploy/${HD_REDIS_OPERATOR} --replicas=0" &&
    wait_until 120 "${HD_REDIS_OPERATOR}'s pods to go" bash -c "[[ -z \"\$(kubectl --context ${CONTEXT} -n ${NEXUS_OPERATORS_NS} get pods -l app.kubernetes.io/name=${HD_REDIS_OPERATOR} -o name)\" ]]" &&
    cmd "k -n ${ns} scale sts/${HD_REDIS_STS} --replicas=0" &&
    wait_until 180 "the redis pods of ${ns} to go" bash -c "[[ -z \"\$(kubectl --context ${CONTEXT} -n ${ns} get pods -l ${HD_REDIS_SELECTOR} -o name)\" ]]"
}
hd_redis_up() { # <tenant>
  local ns="tenant-$1" rc=0
  [[ "${HD_REDIS_DOWN}" -eq 1 ]] || return 0
  cmd "k -n ${ns} scale sts/${HD_REDIS_STS} --replicas=${HD_REDIS_STS_REPLICAS}" || rc=1
  cmd "k -n ${ns} rollout status sts/${HD_REDIS_STS} --timeout=300s" || rc=1
  cmd "k -n ${NEXUS_OPERATORS_NS} scale deploy/${HD_REDIS_OPERATOR} --replicas=${HD_REDIS_OP_REPLICAS}" || rc=1
  cmd "k -n ${NEXUS_OPERATORS_NS} rollout status deploy/${HD_REDIS_OPERATOR} --timeout=180s" || rc=1
  [[ "${rc}" -eq 0 ]] && HD_REDIS_DOWN=0
  return "${rc}"
}

# ---------------------------------------------------------------------------------------------------
# The group

group_hardening() {
  HARDENING_RAN=1
  hd_setup || { hd_teardown; return 1; }
  [[ -n "${HD_STEPS}" ]] && note "hardening steps:${HD_STEPS}(h0 and h9 always)"
  hd_step_on h1 && hd_dedupe
  hd_step_on h2 && hd_restart
  hd_step_on h3 && hd_dns_latency
  hd_teardown
  mailpit_pf_stop
  return 0
}

hd_setup() {
  ev_open 89-h0-hardening-setup.txt "Hardening preconditions: the invitationSentAt status field, Mailpit, a dedicated Tenant ${HD_TENANT} invited (h1, h2, h3)"
  local e
  if [[ "${BOOTSTRAP_RAN}" -eq 0 ]]; then   # bs_setup did this when the bootstrap group ran first
    : >"${BS_VALUES}"
    chmod 600 "${BS_VALUES}"
    mkdir -p "${BS_LOGS}" && chmod 700 "${BS_LOGS}"
    BS_RUN_ID="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    for e in $(k get tenants -o json 2>/dev/null | jq -r '.items[].spec.admin.email // empty'); do bs_remember email "${e}"; done
    extract_ca || { check "setup" "root CA extracted" 1; return 1; }
  fi
  HD_T0="$(date -u +%s)" HD_MAIL_IDS=""
  for e in "$(bs_admin_email "${HD_TENANT}")" "$(hd_address a)" "$(hd_address b)"; do bs_remember email "${e}"; done
  bs_remember name "${BS_FIRST[${HD_TENANT}]}"
  bs_remember name "${BS_LAST[${HD_TENANT}]}"
  HD_FAKE_TOKEN="$(bs_fake_token)"
  bs_remember token "${HD_FAKE_TOKEN}"
  note "run id ${BS_RUN_ID}; Tenant ${HD_TENANT} (label ${HD_LABEL}, not ${BS_LABEL}); the direct sends go to <tenant>-dedupe-<a|b>-<run id> at example.com"

  printf '$ %s\n' "k get crd tenants.tlm.quantaspace.com -o json | jq <status.${HD_SENT_AT} in the storage schema>" >>"${EV}"
  k get crd tenants.tlm.quantaspace.com -o json | jq -e --arg f "${HD_SENT_AT}" \
    '[.spec.versions[]|select(.storage)][0].schema.openAPIV3Schema.properties.status.properties[$f]|.type=="string" and .format=="date-time"' >/dev/null
  check "hardening 2" "the Tenant CRD has status.${HD_SENT_AT} (date-time)" $?
  mail_list | jq -e '.messages|type=="array"' >/dev/null 2>&1
  check "setup" "the Mailpit API answers through a port-forward" $? || return 1

  note "## a clean slate: ${HD_TENANT} of an earlier run"
  if k get tenant "${HD_TENANT}" >/dev/null 2>&1; then
    cmd "k delete tenant ${HD_TENANT} --wait=false"
    wait_until 300 "namespace tenant-${HD_TENANT} gone" bash -c "! kubectl --context ${CONTEXT} get namespace tenant-${HD_TENANT} >/dev/null 2>&1" \
    && wait_until 60 "Tenant ${HD_TENANT} gone" tenant_absent "${HD_TENANT}"
  fi
  BS_DOC[${HD_TENANT}]="$(hd_tenant_doc "${HD_TENANT}")"
  doc "${HD_TENANT}.json" "${BS_DOC[${HD_TENANT}]}"
  expect_allowed "setup" "create Tenant ${HD_TENANT} (subscription, redis and notification on)" "k apply --server-side --field-manager=tlm-e2e -f \$M/${HD_TENANT}.json" || return 1
  wait_until "${READY_TIMEOUT}" "Tenant ${HD_TENANT} invited" tenant_is "${HD_TENANT}" '.status.invitationSent==true'
  check "setup" "${HD_TENANT}: invitationSent true" $? || return 1
  bs_status "${HD_TENANT}"
  wait_until 60 "one message to the admin of ${HD_TENANT}" mail_count_is "${HD_TENANT}" 1
  record_mail_count "setup" "${HD_TENANT}" 1 "after the first invite"
  hd_read_new_mail "${HD_TENANT}"
  bs_check "setup" "${HD_TENANT}: the welcome email has the bootstrap 30 content" $? "faults: ${WELCOME_FAULTS}"
  e="$(hd_sent_at "${HD_TENANT}")"
  note "  status.${HD_SENT_AT}: ${e:-unset}"
  [[ "$(epoch "${e}")" -ge $((HD_T0 - 5)) ]]
  check "hardening 2" "${HD_TENANT}: status.${HD_SENT_AT} is set by the first invite, after the Tenant was created" $? "${e:-unset}"
  [[ "$(hd_notif_pods "${HD_TENANT}" | grep -c .)" -ge 2 ]]
  check "setup" "${HD_TENANT} runs at least two Ready ${HOOK_INVITE_BP} pods" $? "$(hd_notif_pods "${HD_TENANT}" | awk '{print $1}' | tr '\n' ' ')"
}

# h1: the same key to each notification pod directly; then Redis down.
hd_dedupe() {
  ev_open 89-h1-notification-dedupe.txt "Notification dedupe across replicas, and Redis down: 503 store_unavailable, no email, then one (h1)"
  local t="${HD_TENANT}" ns="tenant-${HD_TENANT}" key_a="e2e-h1-${BS_RUN_ID}-a" key_b="e2e-h1-${BS_RUN_ID}-b" targets=() out n0 v s0 s1 msg rv
  local h1_t0
  h1_t0="$(date -u +%s)"
  hd_client_pod
  check "hardening 1" "the operator-labelled client pod ${OP_NS}/${HD_CLIENT_POD} runs with the operator's client certificate" $? || return 0
  mapfile -t targets < <(hd_notif_pods "${t}" | awk -v p="${HD_NOTIF_PORT}" '{print $2 ":" p}')
  bs_cmd "k -n ${ns} get pods -l app.kubernetes.io/name=${HOOK_INVITE_BP} -o wide"
  note "  targets (pod IPs, bypassing the Service): ${targets[*]}"
  printf '$ %s\n' "k -n ${OP_NS} exec ${HD_CLIENT_POD} -- python3 -c \"\$PROBE_PY\" <each pod IP> ${HD_NOTIF_PORT} tcp   # retried while Calico catches up" >>"${EV}"
  for v in "${targets[@]}"; do
    wait_until 90 "${HD_CLIENT_POD} to connect to ${v}" tcp_ok "${OP_NS}" "${HD_CLIENT_POD}" "${v%:*}" "${v##*:}"
  done
  note "${WELCOME_PY}"

  note "## the same Idempotency-Key to every pod at once"
  out="$(hd_post "${key_a}" "$(hd_address a)" "${targets[@]}")"
  welcome_results_are "${out}" 1 $((${#targets[@]} - 1)) 0
  check "hardening 1" "${#targets[@]} pods, one key at once: exactly one '${HD_WELCOME_SENT}', every other '${HD_WELCOME_DUP}'" $? "$(grep '^R ' <<<"${out}" | tr '\n' ';')"
  out="$(hd_post "${key_a}" "$(hd_address a)" "${targets[@]}")"
  welcome_results_are "${out}" 0 "${#targets[@]}" 0
  check "hardening 1" "the same key again on every pod: '${HD_WELCOME_DUP}' from each" $? "$(grep '^R ' <<<"${out}" | tr '\n' ';')"
  sleep 10
  printf '$ %s\n' "curl -s 'http://127.0.0.1:<port-forward>/api/v1/search?limit=1000&query=to:\"<dedupe address a>\"' | jq .messages_count" >>"${EV}"
  v="$(mail_count "$(hd_address a)")"
  note "  ${v}"
  [[ "${v}" == 1 ]]
  check "hardening 1" "Mailpit holds exactly one message to the dedupe address" $? "got ${v}"
  printf '$ %s\n' "k -n ${ns} exec ${HD_REDIS_STS}-0 -c redis -- ${HD_REDIS_CLI[*]} GET ${HD_REDIS_KEY_PREFIX}${key_a}" >>"${EV}"
  v="$(k -n "${ns}" exec "${HD_REDIS_STS}-0" -c redis -- "${HD_REDIS_CLI[@]}" GET "${HD_REDIS_KEY_PREFIX}${key_a}" 2>&1 | tail -1)"
  note "  ${v}"
  [[ "${v}" == sent ]]
  check "hardening 1" "Redis holds ${HD_REDIS_KEY_PREFIX}<key> = sent" $? "got ${v}"
  scrape_now "${ns}"
  v="$(prom_increase "${h1_t0}" "nexus_notification_emails_total{tenant=\"${t}\",kind=\"welcome\",result=\"duplicate\"}")"
  counter_rose 0 "${v}" "${#targets[@]}"
  check "hardening 1" "nexus_notification_emails_total{result=\"duplicate\"} of ${t} rose by at least ${#targets[@]} (+${v})" $?

  note "## Redis down: ${HD_REDIS_OPERATOR} and sts/${HD_REDIS_STS} of ${ns} scaled to 0"
  hd_redis_down "${t}"
  check "hardening 1" "the redis pods of ${ns} are gone" $? || { hd_redis_up "${t}"; hd_client_pod_delete; return 0; }
  mapfile -t targets < <(hd_notif_pods "${t}" all | awk -v p="${HD_NOTIF_PORT}" '{print $2 ":" p}')
  bs_cmd "k -n ${ns} get pods -l app.kubernetes.io/name=${HOOK_INVITE_BP} -o wide"
  out="$(hd_post "${key_b}" "$(hd_address b)" "${targets[@]}")"
  welcome_results_are "${out}" 0 0 "${#targets[@]}"
  check "hardening 1" "a new key to every pod while Redis is down: '${HD_STORE_DOWN}' from each" $? "$(grep '^R ' <<<"${out}" | tr '\n' ';')"

  note "## a resend while Redis is down: TLM's invite gets 503 and retries; invitationSent stays false"
  n0="$(mail_count "$(bs_admin_email "${t}")")"
  s0="$(hd_sent_at "${t}")"
  rv="h1-${BS_RUN_ID}"
  cmd "k annotate tenant ${t} ${RESEND_ANNOTATION}=${rv} --overwrite"
  wait_until 180 "the AdminProvisioned message to name the store failure on ${t}" bash -c \
    "kubectl --context ${CONTEXT} get tenant ${t} -o json | jq -e --arg re '${HD_STORE_DOWN_MSG_RE}' --arg v '${rv}' '.status.inviteResendHandled==\$v and (.status.invitationSent // false)==false and ([.status.conditions[]?|select(.type==\"AdminProvisioned\" and (.message // \"\"|test(\$re)))]|length==1)' >/dev/null"
  msg="$(cond "${t}" AdminProvisioned message)"
  bs_status "${t}"
  bs_check "hardening 1" "inviteResendHandled ${rv}, invitationSent false, and the AdminProvisioned message matches /${HD_STORE_DOWN_MSG_RE}/" $? "reason $(cond "${t}" AdminProvisioned reason): ${msg}"
  sleep 30
  tenant_is "${t}" '(.status.invitationSent // false)==false'
  check "hardening 1" "30s later ${t} is still not invited" $?
  printf '$ %s\n' "curl -s 'http://127.0.0.1:<port-forward>/api/v1/search?limit=1000&query=to:\"<admin of ${t}>\"' | jq .messages_count; same for <dedupe address b>" >>"${EV}"
  v="$(mail_count "$(bs_admin_email "${t}")") $(mail_count "$(hd_address b)")"
  note "  ${v}"
  [[ "${v}" == "${n0} 0" ]]
  check "hardening 1" "no email while Redis is down: the admin still has ${n0}, the address of the 503 key 0" $? "got ${v}"
  scrape_now "${ns}"
  v="$(prom_increase "${h1_t0}" "$(http_sel "${t}" POST "${HOOK_INVITE_PATH}" "${HD_STORE_DOWN%% *}")")"
  counter_rose 0 "${v}" 1
  check "hardening 1" "http_requests_total{route=\"${HOOK_INVITE_PATH}\",code=\"${HD_STORE_DOWN%% *}\"} of ${t} rose (+${v}, every pod)" $?
  v="$(prom_increase "${h1_t0}" "nexus_notification_emails_total{tenant=\"${t}\",kind=\"welcome\",result=\"${HD_STORE_DOWN#* }\"}")"
  counter_rose 0 "${v}" "${#targets[@]}"
  check "hardening 1" "nexus_notification_emails_total{result=\"${HD_STORE_DOWN#* }\"} of ${t} rose by at least ${#targets[@]} (+${v})" $?

  note "## Redis back"
  hd_redis_up "${t}"
  check "hardening 1" "sts/${HD_REDIS_STS} and ${HD_REDIS_OPERATOR} are back at their replicas" $?
  wait_until "${BOOTSTRAP_TIMEOUT}" "invitationSent on ${t}" tenant_is "${t}" '.status.invitationSent==true'
  check "hardening 1" "the retried invite succeeds: invitationSent true, reason $(cond "${t}" AdminProvisioned reason)" $?
  scrape_now "${ns}"   # or the last slow 503 would count as a send after HD_BACK_T
  HD_BACK_T="$(date -u +%s)"
  wait_until 60 "message $((n0 + 1)) to the admin of ${t}" mail_count_is "${t}" $((n0 + 1))
  sleep 30
  record_mail_count "hardening 1" "${t}" $((n0 + 1)) "30s after the retried invite: exactly one more"
  hd_read_new_mail "${t}"
  bs_check "hardening 1" "the message after the Redis outage has the bootstrap 30 content" $? "faults: ${WELCOME_FAULTS}"
  s1="$(hd_sent_at "${t}")"
  note "  status.${HD_SENT_AT}: ${s0:-unset} -> ${s1:-unset}"
  [[ "$(epoch "${s1}")" -gt "$(epoch "${s0}")" ]]
  check "hardening 2" "status.${HD_SENT_AT} moves on the resend that succeeded after the outage" $?
  hd_client_pod_delete   # it carries the operator's pod label: gone before anything selects operator pods again
}

# h2: a resend, the operator restarted right after it, then the activation through the setup page.
hd_restart() {
  ev_open 89-h2-invitation-sent-at.txt "The poll interval survives an operator restart: invitationSentAt, then adminActivated within ${ACTIVATION_SECONDS}s (h2)"
  local t="${HD_TENANT}" s0 s1 s2 rv age wait_s pw="${TMP}/pw-${HD_TENANT}" t0 n0 prov
  prov="$(cond "${t}" AdminProvisioned lastTransitionTime)"
  age=$(($(date -u +%s) - $(epoch "${prov}")))
  wait_s=$((HD_H2_MIN_AGE - age))
  if ((wait_s > 0)); then
    note "## AdminProvisioned is ${age}s old; we wait ${wait_s}s so the fallback (age/10) polls slower than ${ACTIVATION_SECONDS}s (E2E_H2_MIN_AGE_SECONDS=${HD_H2_MIN_AGE})"
    sleep "${wait_s}"
  fi
  s0="$(hd_sent_at "${t}")"
  n0="$(mail_count "$(bs_admin_email "${t}")")"
  rv="h2-${BS_RUN_ID}"
  cmd "k annotate tenant ${t} ${RESEND_ANNOTATION}=${rv} --overwrite"
  wait_until 180 "inviteResendHandled ${rv} and invitationSent on ${t}" tenant_is "${t}" ".status.inviteResendHandled==\"${rv}\" and .status.invitationSent==true"
  check "hardening 2" "the resend is handled: inviteResendHandled ${rv}, invitationSent true" $?
  s1="$(hd_sent_at "${t}")"
  note "  status.${HD_SENT_AT}: ${s0:-unset} -> ${s1:-unset}; AdminProvisioned lastTransitionTime ${prov}"
  [[ -n "${s0}" && "$(epoch "${s1}")" -gt "$(epoch "${s0}")" ]]
  check "hardening 2" "status.${HD_SENT_AT} moves on the resend" $?

  note "## restart the tenant operator right after the resend"
  save_operator_log
  cmd "k -n ${OP_NS} rollout restart deploy/${OP_DEPLOY}" && operator_rollout
  check "hardening 2" "kubectl rollout restart of ${OP_DEPLOY} completed" $?
  s2="$(hd_sent_at "${t}")"
  [[ -n "${s2}" && "${s2}" == "${s1}" ]]
  check "hardening 2" "status.${HD_SENT_AT} survives the restart unchanged (${s2:-unset})" $?
  age=$(($(date -u +%s) - $(epoch "${prov}")))
  note "  poll interval now: $(poll_every $(($(date -u +%s) - $(epoch "${s2}"))))s from ${HD_SENT_AT}; the AdminProvisioned fallback alone would give $(poll_every "${age}")s"

  note "## activate the admin through the setup page (the new link)"
  wait_until 60 "message $((n0 + 1)) to the admin of ${t}" mail_count_is "${t}" $((n0 + 1))
  hd_read_new_mail "${t}"
  bs_check "hardening 2" "the resent message has the bootstrap 30 content" $? "faults: ${WELCOME_FAULTS}"
  setup_get "${t}" "${BS_TOK[${t}]}"
  [[ "${SG_CODE}" == 200 ]] && setup_headers_ok "${TMP}/sg.h" "${BS_TOK[${t}]}"
  bs_check "bootstrap 27" "${t}: GET on the link: 200 with the bootstrap 27 headers" $? "${SG_CODE}; ${HDR_FAULTS}"
  bs_password "${pw}"
  t0=${SECONDS}
  setup_post "${t}" "${BS_TOK[${t}]}" "${pw}"
  [[ "${SP_CODE} ${SP_BODY}" == '200 {"state":"active"}' ]]
  bs_check "hardening 2" "POST ${SETUP_PATH} with the new token: 200 {\"state\":\"active\"}" $? "${SP_CODE} ${SP_BODY}"
  wait_until "${ACTIVATION_SECONDS}" "adminActivated on ${t}" tenant_is "${t}" '.status.adminActivated==true'
  bs_check "hardening 2" "status.adminActivated true $((SECONDS - t0))s after the setup, the operator restarted just before (limit ${ACTIVATION_SECONDS}s)" $?
  bs_status "${t}"
}

# h3: CoreDNS answers localdomain itself; every welcome send of the run stays under HD_SEND_LIMIT_S.
hd_dns_latency() {
  ev_open 89-h3-dns-and-send-latency.txt "localdomain NXDOMAIN and relative names within ${HD_NX_LIMIT_MS}ms from a tenant pod; welcome sends under ${HD_SEND_LIMIT_S}s (h3)"
  local t="${HD_TENANT}" ns="tenant-${HD_TENANT}" out names nx rel n les bound since c b slow=0 total=0 bad="" q start end v
  nx=("${PG_CLUSTER}-rw.${ns}.svc.cluster.local.localdomain." "e2e-h3-absent.localdomain.")
  rel=("${PG_CLUSTER}-rw" "${MAIL_HOST}")   # MAIL_HOST has 4 dots: under ndots 5 it walks the search list, localdomain included
  names=("${nx[@]}" "${rel[@]}")
  note "${DNS_PY}"
  out="$(cmd "k -n ${ns} exec deploy/${HOOK_INVITE_BP} -- python3 -c \"\$DNS_PY\" ${names[*]}")"
  for n in "${nx[@]}"; do
    dns_line_ok "${out}" "${n}" NXDOMAIN "${HD_NX_LIMIT_MS}"
    check "hardening 3" "${n}: NXDOMAIN within ${HD_NX_LIMIT_MS}ms" $? "$(grep -F " ${n} " <<<"${out}")"
  done
  for n in "${rel[@]}"; do
    dns_line_ok "${out}" "${n}" RESOLVED "${HD_NX_LIMIT_MS}"
    check "hardening 3" "the relative name ${n} resolves within ${HD_NX_LIMIT_MS}ms" $? "$(grep -F " ${n} " <<<"${out}")"
  done

  note "## every welcome send in the run under ${HD_SEND_LIMIT_S}s: Tempo's smtp.send spans with result=sent"
  start="$(epoch "${RUN_START_TS}")" end="$(date +%s)"
  q="{ name = \"smtp.send\" && span.result = \"sent\" }"
  printf '$ %s\n' "tempo_count '${q}' <run start> <now>" >>"${EV}"
  v="$(tempo_count "${q}" "${start}" "${end}")"
  note "  ${v:-error}"
  counter_rose 0 "${v:-x}" 1
  check "hardening 3" "Tempo has smtp.send spans with result=sent in the run" $? "${v:-search failed}"
  q="{ name = \"smtp.send\" && span.result = \"sent\" && duration > ${HD_SEND_LIMIT_S}s }"
  printf '$ %s\n' "tempo_count '${q}' <run start> <now>" >>"${EV}"
  v="$(tempo_count "${q}" "${start}" "${end}")"
  note "  ${v:-error}"
  [[ "${v}" == 0 ]]
  check "hardening 3" "no smtp.send span with result=sent took more than ${HD_SEND_LIMIT_S}s" $? "${v:-search failed}"

  note "## the same from Prometheus: POST ${HOOK_INVITE_PATH} durations, on Tenants without an injected failure"
  mapfile -t les < <(promq "count by (le) (http_request_duration_seconds_bucket{method=\"POST\",route=\"${HOOK_INVITE_PATH}\"})" 2>/dev/null | jq -r '.data.result[].metric.le')
  bound="$(hist_bound "${HD_SEND_LIMIT_S}" "${les[@]}")"
  note "  buckets: ${les[*]:-none}; we count requests above le=${bound:-none}, the largest bound at or under ${HD_SEND_LIMIT_S}s"
  [[ -n "${bound}" ]] || { check "hardening 3" "a bucket bound at or under ${HD_SEND_LIMIT_S}s" 1; return 0; }
  # hotel had Mailpit at 0 (its sends fail after the 5s socket timeout, by design); lima's window starts after Redis
  # came back (its 503s are no sends). The duration histogram has no code label, so we choose the windows instead.
  local cases=()
  [[ "${BOOTSTRAP_RAN}" -eq 1 ]] && cases+=("${B_FREE} ${BS_T0}" "${B_SUB} ${BS_T0}" "${B_SMOKE} ${BS_T0}")
  since="${HD_BACK_T}"
  [[ "${since}" -gt 0 ]] || since="${HD_T0}"
  cases+=("${t} ${since}")
  scrape_now "${ns}"
  for c in "${cases[@]}"; do
    read -r n since <<<"${c}"
    c="$(prom_increase "${since}" "$(http_sel "${n}" POST "${HOOK_INVITE_PATH}" "" http_request_duration_seconds_count)")"
    b="$(prom_increase "${since}" "http_request_duration_seconds_bucket{tenant=\"${n}\",method=\"POST\",route=\"${HOOK_INVITE_PATH}\",le=\"${bound}\"}")"
    note "  ${n} since ${since}: ${c} requests, ${b} within le=${bound}"
    if [[ "${c}" =~ ^[0-9.]+$ && "${b}" =~ ^[0-9.]+$ ]]; then
      total="$(awk -v a="${total}" -v x="${c}" 'BEGIN { print a + x }')"
      slow="$(awk -v a="${slow}" -v x="${c}" -v y="${b}" 'BEGIN { print a + x - y }')"
    else
      bad+="${n} "
    fi
  done
  [[ -z "${bad}" ]] && counter_rose 0 "${total}" 1 && awk -v s="${slow}" 'BEGIN { exit !(s + 0 == 0) }'
  check "hardening 3" "every POST ${HOOK_INVITE_PATH} on those Tenants finished within le=${bound} (${total} requests, ${slow} slower)" $? "${bad:+query failed for ${bad}}"
}

hd_teardown() {
  ev_open 89-h9-hardening-teardown.txt "Teardown: ${HD_TENANT} deleted; its service logs hold no registered value"
  local f hits
  hd_redis_up "${HD_TENANT}"
  bs_save_tenant_logs "${HD_TENANT}"
  note "\$ leak_scan <${HD_TENANT}'s auth and notification logs>   # 'file:line kind'"
  for f in "${BS_LOGS}/svc-${HD_TENANT}-"*.log; do
    [[ -e "${f}" ]] || continue
    hits="$(leak_scan "${f}" | sed "s#^${BS_LOGS}/##")"
    note "  $(basename "${f}"): $(grep -c . <<<"${hits}") hit(s) $(awk '{print $2}' <<<"${hits}" | sort | uniq -c | tr -s ' \n' ' ')"
    [[ -z "${hits}" ]]
    check "hardening 1" "$(basename "${f}"): no admin email or name, token or password" $?
  done
  cmd "k delete tenant ${HD_TENANT} --wait=false --ignore-not-found"
  wait_until 300 "namespace tenant-${HD_TENANT} gone" bash -c "! kubectl --context ${CONTEXT} get namespace tenant-${HD_TENANT} >/dev/null 2>&1" \
    && wait_until 60 "Tenant ${HD_TENANT} gone" tenant_absent "${HD_TENANT}"
  check "setup" "Tenant ${HD_TENANT} and its namespace are gone" $?
}

# hd_cleanup: from tenant-e2e.sh's EXIT trap, before bs_cleanup deletes the probe pods. Redis and its operator
# come back to their replicas.
hd_cleanup() {
  if [[ "${HD_REDIS_DOWN}" -eq 1 ]]; then
    echo "==> restoring sts/${HD_REDIS_STS} in tenant-${HD_TENANT} and ${HD_REDIS_OPERATOR}" >&2
    k -n "tenant-${HD_TENANT}" scale sts/"${HD_REDIS_STS}" --replicas="${HD_REDIS_STS_REPLICAS}" >&2 || true
    k -n "${NEXUS_OPERATORS_NS}" scale deploy/"${HD_REDIS_OPERATOR}" --replicas="${HD_REDIS_OP_REPLICAS}" >&2 || true
    HD_REDIS_DOWN=0
  fi
}

# ---------------------------------------------------------------------------------------------------
# Self-tests (run inside tenant-e2e.sh's self_test: its t helper and counters; never name a local n or fails)

hd_self_test() {
  local saved_steps="${HD_STEPS}" o doc
  t "hd_select_steps: h1,h3" pass hd_select_steps h1,h3
  t "hd_select_steps: h1,h3 selects ' h1 h3 '" pass test "${HD_STEPS}" == " h1 h3 "
  t "hd_select_steps: a repeat is one" pass test "$(hd_select_steps h2,h2 && echo "${HD_STEPS}")" == " h2 "
  t "hd_select_steps: h0 is not selectable" fail hd_select_steps h0
  t "hd_select_steps: an unknown step" fail hd_select_steps h1,h4
  t "hd_select_steps: nothing" fail hd_select_steps ""
  HD_STEPS=" h2 "
  t "hd_step_on: a selected step" pass hd_step_on h2
  t "hd_step_on: a step left out" fail hd_step_on h1
  HD_STEPS=""
  t "hd_step_on: every step when none was selected" pass hd_step_on h3
  HD_STEPS="${saved_steps}"

  doc="$(BS_RUN_ID=st hd_tenant_doc "${HD_TENANT}")"
  t "hd_tenant_doc: our label, not the bootstrap one" pass jq -e --arg m "${BS_LABEL}" --arg h "${HD_LABEL}" '.metadata.labels[$h]=="true" and (.metadata.labels|has($m)|not)' <<<"${doc}"
  t "hd_tenant_doc: subscription, redis and notification left on" pass jq -e '.spec.plan=="subscription" and (.spec.features|has("redis")|not) and (.spec.features|has("notification")|not)' <<<"${doc}"
  t "hd_tenant_doc: the admin is the fixture's" pass jq -e --arg f "${BS_FIRST[${HD_TENANT}]}" '.spec.admin.firstName==$f and (.spec.admin.email|endswith("@example.com"))' <<<"${doc}"
  o="$(hd_welcome_body a@example.com https://lima.example.test tok)"
  t "hd_welcome_body: the six contract fields" pass jq -e 'keys==["email","expiresAt","firstName","lastName","setupURL","tenantURL"] and .setupURL=="https://lima.example.test/setup?token=tok"' <<<"${o}"

  local once=$'R 0 HTTP 202 sent 41\nR 1 HTTP 200 duplicate 39' twice=$'R 0 HTTP 202 sent 41\nR 1 HTTP 202 sent 44'
  t "welcome_results_are: one sent, one duplicate" pass welcome_results_are "${once}" 1 1 0
  t "welcome_results_are: two sent (no cross-pod dedupe)" fail welcome_results_are "${twice}" 1 1 0
  t "welcome_results_are: 503 in_flight is no duplicate" fail welcome_results_are $'R 0 HTTP 202 sent 41\nR 1 HTTP 503 in_flight 5004' 1 1 0
  t "welcome_results_are: 503 in_flight is no store_unavailable" fail welcome_results_are $'R 0 HTTP 503 in_flight 5004' 0 0 1
  t "welcome_results_are: a 409 in-flight answer is no duplicate" fail welcome_results_are $'R 0 HTTP 202 sent 41\nR 1 HTTP 409 in_flight 10000' 1 1 0
  t "welcome_results_are: a connect failure is no answer" fail welcome_results_are $'R 0 HTTP 202 sent 41\nR 1 CONNECT_FAILED ConnectionRefusedError - 0' 1 1 0
  t "welcome_results_are: one line is not two" fail welcome_results_are 'R 0 HTTP 202 sent 41' 1 1 0
  t "welcome_results_are: every pod 503 store_unavailable" pass welcome_results_are $'R 0 HTTP 503 store_unavailable 12\nR 1 HTTP 503 store_unavailable 9' 0 0 2
  t "welcome_results_are: a send while the store is down" fail welcome_results_are $'R 0 HTTP 202 sent 12\nR 1 HTTP 503 store_unavailable 9' 0 0 2
  t "welcome_results_are: a 503 smtp error is not store_unavailable" fail welcome_results_are $'R 0 HTTP 503 smtp_unavailable 12' 0 0 1
  t "welcome_results_are: output with no R lines" fail welcome_results_are 'Traceback (most recent call last):' 0 0 0

  local dns=$'D a.localdomain. NXDOMAIN 3\nD b.localdomain. NXDOMAIN 5012\nD postgres-db-rw RESOLVED 2\nD x EAI_AGAIN 4\nD y RESOLVED 999'
  t "dns_line_ok: NXDOMAIN in 3ms" pass dns_line_ok "${dns}" a.localdomain. NXDOMAIN 1000
  t "dns_line_ok: NXDOMAIN after 5s" fail dns_line_ok "${dns}" b.localdomain. NXDOMAIN 1000
  t "dns_line_ok: resolved in 2ms" pass dns_line_ok "${dns}" postgres-db-rw RESOLVED 1000
  t "dns_line_ok: EAI_AGAIN (a timeout) is no NXDOMAIN" fail dns_line_ok "${dns}" x NXDOMAIN 1000
  t "dns_line_ok: 999ms is under 1000" pass dns_line_ok "${dns}" y RESOLVED 1000
  t "dns_line_ok: a name we never looked up" fail dns_line_ok "${dns}" z RESOLVED 1000
  t "dns_line_ok: the name must match exactly" fail dns_line_ok "${dns}" postgres-db RESOLVED 1000

  t "hist_bound: 2s with the nexus buckets is le=1.0" pass test "$(hist_bound 2 0.005 0.5 1.0 2.5 5.0 +Inf)" == 1.0
  t "hist_bound: 2.5s is le=2.5" pass test "$(hist_bound 2.5 1.0 2.5 5.0 +Inf)" == 2.5
  t "hist_bound: an exact 2.0 bucket" pass test "$(hist_bound 2 1.0 2.0 2.5 +Inf)" == 2.0
  t "hist_bound: never a bound over the limit" fail test "$(hist_bound 2 2.5 5.0 +Inf)" == 2.5
  t "hist_bound: no buckets" fail hist_bound 2
  t "poll_every: 30s minimum" pass test "$(poll_every 120)" == 30
  t "poll_every: age/10" pass test "$(poll_every 900)" == 90
  t "poll_every: 10m maximum" pass test "$(poll_every 86400)" == 600

  t "WELCOME_PY compiles" pass python3 -I -c 'import sys; compile(sys.argv[1], "WELCOME_PY", "exec")' "${WELCOME_PY}"
  t "DNS_PY compiles" pass python3 -I -c 'import sys; compile(sys.argv[1], "DNS_PY", "exec")' "${DNS_PY}"
  o="$(python3 -I -c "${DNS_PY}" localhost 2>&1)"
  t "DNS_PY: localhost resolves, in its line format" pass grep -qE '^D localhost RESOLVED [0-9]+$' <<<"${o}"
}
