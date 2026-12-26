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
# and add one run_check line in main(), or run_ready_check for a state that may flap briefly.
# Env: CHECK_WAIT_SECONDS (default 120): how long run_ready_check retries a Ready or Available
# check before it fails; 0 checks once.
# Env: CLUSTER_NAME.
# The root domain and the wildcard's issuer come from the cluster: the domain from the tenant operator's
# ConfigMap, the issuer from the wildcard Certificate's issuerRef, and staging or production from that
# ClusterIssuer's ACME server. So a plain run checks whatever setup platform-up installed. The platform-up TLS
# settings override what we read: TLM_ROOT_DOMAIN sets the domain, and TLM_ACME_ENABLED=1 or 0 (platform-up
# sets it), or TLM_CLOUDFLARE_TOKEN_SECRET (or its GCP variable) together with TLM_ACME_EMAIL or
# TLM_ACME_EMAIL_GCP_SECRET, sets the issuer; TLM_ACME_SERVER then says staging or production. We never
# need the email itself. The checks still prove the setup is real: the domain we read must match the
# Certificate, and Envoy must serve a certificate that verifies against that issuer.
set -uo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-tlm}"
CONTEXT="kind-${CLUSTER_NAME}"
CRD_NAMES=(
  tenants.tlm.quantaspace.com
  extendednamespaces.tlm.quantaspace.com
  serviceblueprints.tlm.quantaspace.com
)
GATEWAY_NAMESPACE="envoy-gateway-system"
PKI_NAMESPACE="platform-pki"
OBSERVABILITY_NAMESPACE="platform-observability"
# The shared Mailpit.
MAIL_NAMESPACE="platform-mail"
MAIL_PROBE_FROM="platform-check@example.com"
MAIL_PROBE_TO="probe@example.com"
DEFAULT_ROOT_DOMAIN="127.0.0.1.nip.io"
ACME_ISSUER="tlm-acme-cloudflare"
# Set by expect_tls_setup before any check runs.
ROOT_DOMAIN="" CHECK_HOST="" CHECK_URL="" CHECK_HTTPS_URL="" WILDCARD_ISSUER="" ACME_STAGING=0 EXPECT_SOURCE=""
OPERATOR_NAMESPACE="tlm-system"
# The tenant operator's webhook objects.
WEBHOOK_CONFIG="tlm-tenant-operator"
WEBHOOK_SERVICE="tlm-tenant-operator"
WEBHOOK_PORT="9443"
TENANT_WEBHOOK="vtenant.tlm.quantaspace.com"
BLUEPRINT_WEBHOOK="vserviceblueprint.tlm.quantaspace.com"
# The denials the probes below must get: an unknown feature and an unknown valueMapping reference.
TENANT_PROBE_DENIAL='spec.features[tlm-webhook-probe-unknown]: Invalid value: "tlm-webhook-probe-unknown": no ServiceBlueprint has this name'
BLUEPRINT_PROBE_DENIAL='spec.valueMapping[x]: Invalid value: "tenant.nope": unknown reference "tenant.nope"'
# CoreDNS answers kind's host search domain (localdomain) itself. The probe pod
# runs in default, which holds no NetworkPolicy, from the Mailpit image the node already has.
DNS_PROBE_NAMESPACE="default"
DNS_PROBE_POD="tlm-platform-check-dns"
DNS_PROBE_NXDOMAIN_NAME="kubernetes.default.svc.cluster.local.localdomain."
# Four dots, under ndots:5: the resolver walks the whole search list, localdomain last, before it
# tries the name as given. Before the fix, the localdomain query waited out an upstream timeout.
DNS_PROBE_RELATIVE_NAME="mailpit.${MAIL_NAMESPACE}.svc.cluster.local"
CHECK_WAIT_SECONDS="${CHECK_WAIT_SECONDS:-120}"
CHECK_POLL_SECONDS=5
FAILED=0

k() { kubectl --context "${CONTEXT}" --request-timeout=20s "$@"; }

# A passing check may print a note, such as how long it waited; we show it after PASS.
run_check() {
  local name="$1" reason
  shift
  if reason="$("$@" 2>&1)"; then
    printf 'PASS %s%s\n' "${name}" "${reason:+ (${reason//$'\n'/ })}"
  else
    printf 'FAIL %s: %s\n' "${name}" "${reason//$'\n'/ }"
    FAILED=1
  fi
}

# Retries a check until it passes or CHECK_WAIT_SECONDS of polling have gone by. On a busy
# single-node kind, etcd stalls can make a controller lose its lease and restart, so a Deployment
# is briefly unavailable. We count polls instead of reading a clock,
# because SECONDS and date follow the wall clock, which jumps across a VM suspend. The wait is
# therefore at least polls x CHECK_POLL_SECONDS, plus the time the kubectl calls took.
wait_for() {
  local max=$(((CHECK_WAIT_SECONDS + CHECK_POLL_SECONDS - 1) / CHECK_POLL_SECONDS)) polls=0 reason first
  until reason="$("$@" 2>&1)"; do
    first="${first:-${reason}}"
    if ((polls >= max)); then
      echo "${reason}; still failing after ${polls} retries ${CHECK_POLL_SECONDS}s apart"
      return 1
    fi
    polls=$((polls + 1))
    sleep "${CHECK_POLL_SECONDS}"
  done
  ((polls == 0)) || echo "passed after ${polls} retries ${CHECK_POLL_SECONDS}s apart; first failure: ${first}"
}

run_ready_check() {
  local name="$1"
  shift
  run_check "${name}" wait_for "$@"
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

# A Deployment scaled to zero still reports Available, so we also require a ready replica.
check_deployment_available() {
  local ns="$1" name="$2" out avail ready
  out="$(jsonpath -n "${ns}" get "deploy/${name}" -o 'jsonpath={.status.conditions[?(@.type=="Available")].status} {.status.readyReplicas}')" || { echo "${out}"; return 1; }
  read -r avail ready <<<"${out}"
  [[ "${avail}" == "True" ]] || { echo "deploy/${name} Available=${avail:-unknown}"; return 1; }
  [[ "${ready:-0}" -gt 0 ]] || { echo "deploy/${name} has no ready replicas"; return 1; }
}

# The operator's leader Lease is held by one of its pods and has not expired. Every replica can be Ready while
# none leads, for example without the Lease RBAC, and then nothing reconciles.
check_operator_leader() {
  local name="$1" lease="$2" out holder renewed seconds pods
  out="$(jsonpath -n "${OPERATOR_NAMESPACE}" get "lease/${lease}" -o 'jsonpath={.spec.holderIdentity}|{.spec.renewTime}|{.spec.leaseDurationSeconds}')" || { echo "${out}"; return 1; }
  IFS='|' read -r holder renewed seconds <<<"${out}"
  [[ -n "${holder}" && -n "${renewed}" && -n "${seconds}" ]] || { echo "Lease ${lease} has no holder"; return 1; }
  pods="$(jsonpath -n "${OPERATOR_NAMESPACE}" get pods -l "app.kubernetes.io/name=${name}" -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}')" || { echo "${pods}"; return 1; }
  # holderIdentity is "<pod>_<uuid>".
  grep -qxF "${holder%_*}" <<<"${pods}" || { echo "Lease ${lease} is held by ${holder}, which is not a ${name} pod"; return 1; }
  (($(date +%s) - $(date -d "${renewed}" +%s) <= seconds)) || { echo "Lease ${lease} lasts ${seconds}s and was last renewed at ${renewed}"; return 1; }
}

check_crd_established() {
  local name="$1" out
  out="$(jsonpath get "crd/${name}" -o 'jsonpath={.status.conditions[?(@.type=="Established")].status}')" || { echo "${out}"; return 1; }
  [[ "${out}" == "True" ]] || { echo "Established=${out:-unknown}"; return 1; }
}

check_condition() {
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
    --resolve "${CHECK_HOST}:80:127.0.0.1" "${CHECK_URL}" 2>&1)" || { echo "${code}"; return 1; }
  [[ "${code}" == "404" ]] || { echo "GET ${CHECK_URL} returned ${code}, want 404"; return 1; }
}

# Trusts only our root CA, so success means the served certificate chains to it and names the host.
# Reads the public ca.crt key only, never tls.key. With the Cloudflare issuer, the wildcard is
# public, so we trust the system CAs instead.
check_gateway_https_404() {
  local ca code status=0
  ca="$(mktemp)"
  code="$(fetch_https_status "${ca}")" || status=1
  rm -f "${ca}"
  [[ "${status}" -eq 0 ]] || { echo "${code}"; return 1; }
  [[ "${code}" == "404" ]] || { echo "GET ${CHECK_HTTPS_URL} returned ${code}, want 404"; return 1; }
}

fetch_https_status() {
  local ca="$1"
  if [[ "${WILDCARD_ISSUER}" != platform-ca ]]; then
    local trust=()
    [[ "${ACME_STAGING}" -eq 0 ]] || trust=(--insecure)
    curl -sS ${trust[@]+"${trust[@]}"} -o /dev/null -w '%{http_code}' --max-time 10 \
      --resolve "${CHECK_HOST}:443:127.0.0.1" "${CHECK_HTTPS_URL}" 2>&1
    return
  fi
  k -n "${PKI_NAMESPACE}" get secret platform-root-ca -o 'jsonpath={.data.ca\.crt}' >"${ca}.b64" 2>&1 ||
    { cat "${ca}.b64"; rm -f "${ca}.b64"; return 1; }
  base64 -d <"${ca}.b64" >"${ca}"
  rm -f "${ca}.b64"
  [[ -s "${ca}" ]] || { echo "ca.crt is empty"; return 1; }
  curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --cacert "${ca}" \
    --resolve "${CHECK_HOST}:443:127.0.0.1" "${CHECK_HTTPS_URL}" 2>&1
}

# The certificate Envoy serves, not just the Certificate object: its SAN is *.<root domain>, and the
# issuer is Let's Encrypt (production) or its "(STAGING)" CA (staging, which no trust store holds,
# so the HTTPS check above skips verification and this one asserts the issuer instead).
check_served_acme_certificate() {
  local cert issuer san
  cert="$(openssl s_client -connect 127.0.0.1:443 -servername "${CHECK_HOST}" </dev/null 2>/dev/null |
    openssl x509 -noout -issuer -ext subjectAltName 2>&1)" || { echo "${cert}"; return 1; }
  issuer="$(grep '^issuer=' <<<"${cert}")"
  san="$(grep 'DNS:' <<<"${cert}")"
  [[ "${san}" == *"DNS:*.${ROOT_DOMAIN}"* ]] || { echo "SAN '${san}', want DNS:*.${ROOT_DOMAIN}"; return 1; }
  if [[ "${ACME_STAGING}" -eq 1 ]]; then
    [[ "${issuer}" == *"(STAGING)"* ]] || { echo "${issuer}, want an issuer CN containing (STAGING)"; return 1; }
  else
    [[ "${issuer}" == *"Let's Encrypt"* && "${issuer}" != *STAGING* ]] ||
      { echo "${issuer}, want a Let's Encrypt production issuer"; return 1; }
  fi
}

# The wildcard names *.<root domain> and comes from the expected issuer.
check_wildcard_certificate() {
  local out names issuer
  out="$(jsonpath -n "${GATEWAY_NAMESPACE}" get certificate/tlm-gateway-wildcard -o 'jsonpath={.spec.dnsNames[*]}|{.spec.issuerRef.name}')" || { echo "${out}"; return 1; }
  IFS='|' read -r names issuer <<<"${out}"
  [[ "${names}" == "*.${ROOT_DOMAIN}" ]] || { echo "dnsNames '${names}', want '*.${ROOT_DOMAIN}'"; return 1; }
  [[ "${issuer}" == "${WILDCARD_ISSUER}" ]] || { echo "issuer ${issuer}, want ${WILDCARD_ISSUER}"; return 1; }
}

# expect_tls_setup: sets ROOT_DOMAIN, the check host and URLs, WILDCARD_ISSUER and ACME_STAGING, from the
# environment where it says, and otherwise from the cluster (see the header).
expect_tls_setup() {
  local from_env=() from_cluster=() server
  if [[ -n "${TLM_ROOT_DOMAIN:-}" ]]; then
    ROOT_DOMAIN="${TLM_ROOT_DOMAIN}"
    from_env+=(domain)
  else
    ROOT_DOMAIN="$(k -n "${OPERATOR_NAMESPACE}" get configmap tlm-tenant-operator -o 'jsonpath={.data.config\.yaml}' 2>/dev/null |
      sed -n 's/^rootDomain: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p')"
    if [[ -n "${ROOT_DOMAIN}" ]]; then from_cluster+=(domain); else ROOT_DOMAIN="${DEFAULT_ROOT_DOMAIN}"; fi
  fi
  if [[ "${TLM_ACME_ENABLED:-}" == 1 ]] ||
    [[ "${TLM_ACME_ENABLED:-}" != 0 && -n "${TLM_ACME_EMAIL:-}${TLM_ACME_EMAIL_GCP_SECRET:-}" && -n "${TLM_CLOUDFLARE_TOKEN_SECRET:-}${TLM_CLOUDFLARE_TOKEN_GCP_SECRET:-}" ]]; then
    WILDCARD_ISSUER="${ACME_ISSUER}"
    # A Let's Encrypt staging certificate chains to a root that no trust store holds.
    [[ "${TLM_ACME_SERVER:-}" != *staging* ]] || ACME_STAGING=1
    from_env+=(issuer)
  elif [[ "${TLM_ACME_ENABLED:-}" == 0 ]]; then
    WILDCARD_ISSUER="platform-ca"
    from_env+=(issuer)
  else
    WILDCARD_ISSUER="$(k -n "${GATEWAY_NAMESPACE}" get certificate tlm-gateway-wildcard -o 'jsonpath={.spec.issuerRef.name}' 2>/dev/null)"
    if [[ "${WILDCARD_ISSUER}" == "${ACME_ISSUER}" ]]; then
      server="$(k get clusterissuer "${ACME_ISSUER}" -o 'jsonpath={.spec.acme.server}' 2>/dev/null)"
      [[ "${server}" != *staging* ]] || ACME_STAGING=1
      from_cluster+=(issuer)
    elif [[ -n "${WILDCARD_ISSUER}" ]]; then
      from_cluster+=(issuer)
    else
      WILDCARD_ISSUER="platform-ca"
    fi
  fi
  CHECK_HOST="check.${ROOT_DOMAIN}"
  CHECK_URL="http://${CHECK_HOST}/"
  CHECK_HTTPS_URL="https://${CHECK_HOST}/"
  EXPECT_SOURCE="from the cluster: ${from_cluster[*]:-nothing}; from the environment: ${from_env[*]:-nothing}"
}

# The Envoy client certificate is for client auth and comes from platform-ca.
check_gateway_client_certificate() {
  local out usages issuer
  out="$(jsonpath -n "${GATEWAY_NAMESPACE}" get certificate/tlm-gateway-client -o 'jsonpath={.spec.usages[*]}|{.spec.issuerRef.name}')" || { echo "${out}"; return 1; }
  IFS='|' read -r usages issuer <<<"${out}"
  [[ " ${usages} " == *" client auth "* ]] || { echo "usages '${usages}' lack client auth"; return 1; }
  [[ "${issuer}" == platform-ca ]] || { echo "issuer ${issuer}, want platform-ca"; return 1; }
}

# The EnvoyProxy that GatewayClass tlm uses presents that certificate and requires TLS 1.3 upstream.
check_envoyproxy_backend_tls() {
  local out secret version
  out="$(jsonpath -n "${GATEWAY_NAMESPACE}" get envoyproxy/tlm-proxy -o 'jsonpath={.spec.backendTLS.clientCertificateRef.name}|{.spec.backendTLS.minVersion}')" || { echo "${out}"; return 1; }
  IFS='|' read -r secret version <<<"${out}"
  [[ "${secret}" == tlm-gateway-client-tls ]] || { echo "clientCertificateRef '${secret}', want tlm-gateway-client-tls"; return 1; }
  [[ "${version}" == "1.3" ]] || { echo "minVersion '${version}', want 1.3"; return 1; }
}

CNPG_NAMESPACE="cnpg-system"
CNPG_VERSION="1.31.0"

# The running operator image tag must be the version platform-up pins.
check_cnpg_image_version() {
  local image
  image="$(jsonpath -n "${CNPG_NAMESPACE}" get deploy/cnpg-controller-manager -o 'jsonpath={.spec.template.spec.containers[0].image}')" || { echo "${image}"; return 1; }
  [[ "${image##*:}" == "${CNPG_VERSION}" ]] || { echo "image ${image}, want tag ${CNPG_VERSION}"; return 1; }
}

check_cnpg_webhooks() {
  local out
  out="$(jsonpath get mutatingwebhookconfiguration/cnpg-mutating-webhook-configuration validatingwebhookconfiguration/cnpg-validating-webhook-configuration -o name)" ||
    { echo "${out}"; return 1; }
}

# Every ServiceBlueprint's spec.target group, version and kind is served by the API.
# Passes with no blueprints; fails for a catalog whose operators are not installed.
check_blueprint_targets() {
  local targets served missing="" line
  targets="$(jsonpath get serviceblueprints.tlm.quantaspace.com -o 'jsonpath={range .items[*]}{.metadata.name} {.spec.target.apiVersion} {.spec.target.kind}{"\n"}{end}')" ||
    { echo "${targets}"; return 1; }
  [[ -n "${targets}" ]] || return 0
  # api-resources columns end with APIVERSION NAMESPACED KIND, whether or not SHORTNAMES is empty.
  served="$(jsonpath api-resources --no-headers)" || { echo "${served}"; return 1; }
  served="$(awk '{ print $(NF-2) " " $NF }' <<<"${served}")"
  while read -r line; do
    [[ -n "${line}" ]] || continue
    read -r name gv kind <<<"${line}"
    grep -qxF "${gv} ${kind}" <<<"${served}" || missing+=" ${name}(${gv} ${kind})"
  done <<<"${targets}"
  [[ -z "${missing}" ]] || { echo "target not served:${missing}"; return 1; }
}

check_statefulset_ready() {
  local ns="$1" name="$2" out ready replicas
  out="$(jsonpath -n "${ns}" get "statefulset/${name}" -o 'jsonpath={.status.readyReplicas} {.spec.replicas}')" || { echo "${out}"; return 1; }
  read -r ready replicas <<<"${out}"
  # An unset readyReplicas leaves one word, which read assigns to ready.
  [[ "${out}" == *" "* && "${ready:-0}" -gt 0 && "${ready}" == "${replicas}" ]] ||
    { echo "statefulset/${name} ready ${ready:-0}/${replicas:-0}"; return 1; }
}

# One query through the API server's service proxy, no retry: platform-up waits for the target.
check_prometheus_target_up() {
  local q body
  q='up%7Bnamespace%3D%22platform-observability%22%2Cservice%3D%22otel-collector%22%7D%20%3D%3D%201'
  body="$(jsonpath get --raw "/api/v1/namespaces/${OBSERVABILITY_NAMESPACE}/services/kps-prometheus:9090/proxy/api/v1/query?query=${q}")" || { echo "${body}"; return 1; }
  grep -q '"status":"success"' <<<"${body}" && ! grep -q '"result":\[\]' <<<"${body}" ||
    { echo "no up result for otel-collector"; return 1; }
}

# The Envoy proxy PodMonitor target (deploy/platform/observability/envoy-proxy-podmonitor.yaml).
check_prometheus_envoy_target_up() {
  local q body
  q='up%7Bjob%3D%22platform-observability%2Fenvoy-proxy%22%7D%20%3D%3D%201'
  body="$(jsonpath get --raw "/api/v1/namespaces/${OBSERVABILITY_NAMESPACE}/services/kps-prometheus:9090/proxy/api/v1/query?query=${q}")" || { echo "${body}"; return 1; }
  grep -q '"status":"success"' <<<"${body}" && ! grep -q '"result":\[\]' <<<"${body}" ||
    { echo "no up result for job platform-observability/envoy-proxy"; return 1; }
}

# Both webhooks are present and the cainjector filled each caBundle. We print no bundle.
check_webhook_ca_bundles() {
  local out names=() line
  out="$(jsonpath get "validatingwebhookconfiguration/${WEBHOOK_CONFIG}" \
    -o 'jsonpath={range .webhooks[*]}{.name} {.clientConfig.caBundle}{"\n"}{end}')" || { echo "${out}"; return 1; }
  while read -r line; do
    [[ -n "${line}" ]] || continue
    [[ "${line}" == *" "?* ]] || { echo "webhook ${line% *} has an empty caBundle"; return 1; }
    names+=("${line%% *}")
  done <<<"${out}"
  [[ " ${names[*]} " == *" ${TENANT_WEBHOOK} "* && " ${names[*]} " == *" ${BLUEPRINT_WEBHOOK} "* ]] ||
    { echo "webhooks '${names[*]}', want ${TENANT_WEBHOOK} and ${BLUEPRINT_WEBHOOK}"; return 1; }
}

check_webhook_endpoints() {
  local out
  out="$(jsonpath -n "${OPERATOR_NAMESPACE}" get endpointslices -l "kubernetes.io/service-name=${WEBHOOK_SERVICE}" \
    -o 'jsonpath={range .items[*]}{.ports[*].port}|{.endpoints[*].conditions.ready}{"\n"}{end}')" || { echo "${out}"; return 1; }
  grep -qE "(^| )${WEBHOOK_PORT}( [^|]*)?\|.*true" <<<"${out}" ||
    { echo "Service ${WEBHOOK_SERVICE} has no ready endpoint on port ${WEBHOOK_PORT}"; return 1; }
}

# The probes match hack/deploy-operator.sh. Each one's only fault is a rule only the webhook checks.
denied_tenant_probe() {
  cat <<'YAML'
apiVersion: tlm.quantaspace.com/v1alpha1
kind: Tenant
metadata:
  name: tlm-webhook-probe
spec:
  displayName: Webhook probe
  subdomain: tlm-webhook-probe
  admin:
    firstName: Webhook
    lastName: Probe
    email: probe@webhook-probe.test
  features:
    tlm-webhook-probe-unknown:
      enabled: false
YAML
}

admitted_tenant_probe() { denied_tenant_probe | sed '/^  features:$/,$d'; }

denied_blueprint_probe() {
  cat <<'YAML'
apiVersion: tlm.quantaspace.com/v1alpha1
kind: ServiceBlueprint
metadata:
  name: webhook-probe
spec:
  target:
    apiVersion: tlm.quantaspace.com/v1alpha1
    kind: WebhookProbe
  eligibility:
    plans: [free]
  defaultEnablement: optIn
  valueMapping:
    x: tenant.nope
  readiness:
    condition: Ready
YAML
}

# Server dry-runs persist nothing. One attempt, no retry: platform-up waits for the webhooks. The webhook answers a field error with reason Invalid, and
# kubectl prints that as 'The <Kind> "<name>" is invalid: <field>: <message>', without the webhook's
# name. So we match the field and the rule's own message, which only the webhook's Go code produces:
# no CRD rule can see the catalog or parse a valueMapping reference.
check_probe_denied() {
  local probe="$1" expected="$2" out
  if out="$("${probe}" | k create --dry-run=server -o name -f - 2>&1)"; then
    echo "${probe} was admitted: ${out}"
    return 1
  fi
  [[ "${out}" == *"${expected}"* ]] || { echo "${probe}: ${out}"; return 1; }
}

check_probe_admitted() {
  local out
  out="$(admitted_tenant_probe | k create --dry-run=server -o name -f - 2>&1)" || { echo "${out}"; return 1; }
}

check_mailpit_service_ports() {
  local out
  out="$(jsonpath -n "${MAIL_NAMESPACE}" get svc/mailpit -o 'jsonpath={range .spec.ports[*]}{.name}={.port} {end}')" || { echo "${out}"; return 1; }
  [[ " ${out}" == *" smtp=1025 "* && " ${out}" == *" http=8025 "* ]] || { echo "ports: ${out:-none}"; return 1; }
}

check_mailpit_policies() {
  local out
  out="$(jsonpath -n "${MAIL_NAMESPACE}" get networkpolicy -o 'jsonpath={.items[*].metadata.name}')" || { echo "${out}"; return 1; }
  [[ " ${out} " == *" default-deny "* && " ${out} " == *" allow-smtp-from-tenants "* ]] || { echo "policies: ${out:-none}"; return 1; }
}

# No HTTPRoute or Ingress may lead to Mailpit: its UI shows every tenant's setup links.
check_mailpit_unrouted() {
  local routes ingresses
  routes="$(jsonpath get httproute -A -o 'jsonpath={range .items[*]}{range .spec.rules[*].backendRefs[*]}{.namespace}/{.name} {end}{end}')" || { echo "${routes}"; return 1; }
  ingresses="$(jsonpath get ingress -A -o 'jsonpath={range .items[*]}{.metadata.namespace} {..service.name} {end}')" || { echo "${ingresses}"; return 1; }
  if grep -qE '(^|[ /])mailpit( |$)|platform-mail/' <<<"${routes}" || grep -qE '(^|[ ])(mailpit|platform-mail)( |$)' <<<"${ingresses}"; then
    echo "a route or ingress names Mailpit: routes '${routes}' ingresses '${ingresses}'"
    return 1
  fi
}

# Sends one probe message over SMTP through a port-forward, finds it once through the Mailpit API, then
# deletes it. The port-forward lives in this function's subshell and is killed on every exit path.
check_mailpit_smtp_probe() (
  local dir pf smtp http subject search id count
  dir="$(mktemp -d)"
  # kubectl itself, not k: killing a backgrounded function would leave kubectl running.
  kubectl --context "${CONTEXT}" --request-timeout=20s -n "${MAIL_NAMESPACE}" port-forward svc/mailpit :1025 :8025 >"${dir}/pf.log" 2>&1 &
  pf=$!
  trap 'kill "${pf}" 2>/dev/null; wait "${pf}" 2>/dev/null; rm -rf "${dir}"' EXIT
  for _ in $(seq 40); do
    smtp="$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\) -> 1025$/\1/p' "${dir}/pf.log")"
    http="$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\) -> 8025$/\1/p' "${dir}/pf.log")"
    [[ -n "${smtp}" && -n "${http}" ]] && break
    sleep 0.25
  done
  [[ -n "${smtp}" && -n "${http}" ]] || { echo "port-forward did not start: $(tr '\n' ' ' <"${dir}/pf.log")"; return 1; }

  subject="platform-check-$(date +%s)-${RANDOM}"
  printf 'From: %s\r\nTo: %s\r\nSubject: %s\r\n\r\nplatform-check SMTP probe\r\n' \
    "${MAIL_PROBE_FROM}" "${MAIL_PROBE_TO}" "${subject}" >"${dir}/probe.eml"
  curl -sS --max-time 10 --url "smtp://127.0.0.1:${smtp}" --mail-from "${MAIL_PROBE_FROM}" \
    --mail-rcpt "${MAIL_PROBE_TO}" --upload-file "${dir}/probe.eml" >"${dir}/smtp.log" 2>&1 ||
    { echo "SMTP send failed: $(tr '\n' ' ' <"${dir}/smtp.log")"; return 1; }

  for _ in $(seq 20); do
    search="$(curl -sS --max-time 5 "http://127.0.0.1:${http}/api/v1/search?query=subject:${subject}" 2>&1)" || search=""
    count="$(grep -o '"messages_count":[0-9]*' <<<"${search}" | head -1 | cut -d: -f2)"
    [[ "${count:-0}" -ge 1 ]] && break
    sleep 0.5
  done
  [[ "${count:-0}" == 1 ]] || { echo "the API shows ${count:-no} probe messages, want 1"; return 1; }
  id="$(grep -o '"ID":"[^"]*"' <<<"${search}" | head -1 | cut -d'"' -f4)"
  [[ -n "${id}" ]] || { echo "the API search returned no message ID"; return 1; }
  curl -sS --max-time 5 -o /dev/null -w '%{http_code}' -X DELETE -H 'Content-Type: application/json' \
    -d "{\"IDs\":[\"${id}\"]}" "http://127.0.0.1:${http}/api/v1/messages" >"${dir}/delete.code" 2>&1
  [[ "$(cat "${dir}/delete.code")" == 200 ]] || { echo "DELETE of the probe got $(cat "${dir}/delete.code")"; return 1; }
  search="$(curl -sS --max-time 5 "http://127.0.0.1:${http}/api/v1/search?query=subject:${subject}" 2>&1)"
  grep -q '"messages_count":0' <<<"${search}" || { echo "the probe is still stored after DELETE"; return 1; }
  echo "sent, found once and deleted ${subject}"
)

# The script the DNS probe pod runs (busybox sh, nslookup, timeout, and musl's getent). Each lookup
# gets 1 s; one that is still waiting is killed and prints no answer.
dns_probe_script() {
  cat <<SCRIPT
fail=0
out="\$(timeout 1 nslookup ${DNS_PROBE_NXDOMAIN_NAME} 2>&1)"
case "\${out}" in
  *NXDOMAIN*) echo "ok ${DNS_PROBE_NXDOMAIN_NAME} NXDOMAIN" ;;
  *) echo "bad ${DNS_PROBE_NXDOMAIN_NAME} gave no NXDOMAIN within 1s: \${out}"; fail=1 ;;
esac
if out="\$(timeout 1 getent hosts ${DNS_PROBE_RELATIVE_NAME} 2>&1)" && [ -n "\${out}" ]; then
  echo "ok ${DNS_PROBE_RELATIVE_NAME} resolved"
else
  echo "bad ${DNS_PROBE_RELATIVE_NAME} did not resolve within 1s"; fail=1
fi
exit "\${fail}"
SCRIPT
}

# Runs dns_probe_script in a throwaway pod with the cluster's ClusterFirst DNS and search list.
# The image is Mailpit's, by the digest its Deployment runs, so the node pulls nothing.
check_coredns_localdomain() {
  local image overrides out rc
  image="$(jsonpath -n "${MAIL_NAMESPACE}" get deploy/mailpit -o 'jsonpath={.spec.template.spec.containers[0].image}')" || { echo "${image}"; return 1; }
  # Strategic merge: the container entry merges into the one kubectl run generates, by name.
  overrides='{"spec":{"automountServiceAccountToken":false,
    "securityContext":{"runAsNonRoot":true,"runAsUser":65534,"runAsGroup":65534,"seccompProfile":{"type":"RuntimeDefault"}},
    "containers":[{"name":"'"${DNS_PROBE_POD}"'","imagePullPolicy":"IfNotPresent",
      "securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
  k -n "${DNS_PROBE_NAMESPACE}" delete pod "${DNS_PROBE_POD}" --ignore-not-found --wait=true >/dev/null 2>&1
  out="$(k -n "${DNS_PROBE_NAMESPACE}" run "${DNS_PROBE_POD}" --image="${image}" --restart=Never \
    --override-type=strategic --overrides="${overrides}" --rm -i --quiet --pod-running-timeout=60s \
    --command -- sh -c "$(dns_probe_script)" 2>&1)"
  rc=$?
  k -n "${DNS_PROBE_NAMESPACE}" delete pod "${DNS_PROBE_POD}" --ignore-not-found >/dev/null 2>&1
  echo "${out}"
  [[ ${rc} -eq 0 && "${out}" != *"bad "* && "${out}" == *"ok ${DNS_PROBE_RELATIVE_NAME}"* ]]
}

main() {
  local image overrides out rc
  image="$(jsonpath -n "${MAIL_NAMESPACE}" get deploy/mailpit -o 'jsonpath={.spec.template.spec.containers[0].image}')" || { echo "${image}"; return 1; }
  overrides='{"apiVersion":"v1","spec":{"automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":65534,"runAsGroup":65534,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"'"${DNS_PROBE_POD}"'","image":"'"${image}"'","imagePullPolicy":"IfNotPresent","command":["sh","-c","'"$(dns_probe_script | sed 's/\\/\\\\/g; s/"/\\"/g' | awk '{printf "%s\\n", $0}')"'"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
  k -n "${DNS_PROBE_NAMESPACE}" delete pod "${DNS_PROBE_POD}" --ignore-not-found --wait=true >/dev/null 2>&1
  out="$(k -n "${DNS_PROBE_NAMESPACE}" run "${DNS_PROBE_POD}" --image="${image}" --restart=Never \
    --overrides="${overrides}" --rm -i --quiet --pod-running-timeout=60s 2>&1)"
  rc=$?
  k -n "${DNS_PROBE_NAMESPACE}" delete pod "${DNS_PROBE_POD}" --ignore-not-found >/dev/null 2>&1
  echo "${out}"
  [[ ${rc} -eq 0 && "${out}" != *"bad "* && "${out}" == *"ok ${DNS_PROBE_RELATIVE_NAME}"* ]]
}

main() {
  [[ "${CHECK_WAIT_SECONDS}" =~ ^[0-9]+$ ]] || { echo "CHECK_WAIT_SECONDS must be a whole number of seconds"; exit 2; }
  expect_tls_setup
  echo "expecting *.${ROOT_DOMAIN} from ${WILDCARD_ISSUER}$([[ "${ACME_STAGING}" -eq 1 ]] && echo " (staging)") (${EXPECT_SOURCE})"
  run_ready_check "node Ready" check_nodes_ready
  run_ready_check "calico-node ready" check_daemonset_ready kube-system calico-node
  run_ready_check "calico-kube-controllers available" check_deployment_available kube-system calico-kube-controllers
  run_ready_check "envoy-gateway available" check_deployment_available "${GATEWAY_NAMESPACE}" envoy-gateway
  run_ready_check "GatewayClass tlm accepted" check_condition gatewayclass/tlm Accepted
  run_ready_check "Gateway tlm-gateway programmed" check_condition gateway/tlm-gateway Programmed "${GATEWAY_NAMESPACE}"
  local cm
  for cm in cert-manager cert-manager-webhook cert-manager-cainjector; do
    run_ready_check "${cm} available" check_deployment_available "${PKI_NAMESPACE}" "${cm}"
  done
  run_ready_check "Certificate platform-root-ca ready" check_condition certificate/platform-root-ca Ready "${PKI_NAMESPACE}"
  run_ready_check "ClusterIssuer platform-ca ready" check_condition clusterissuer/platform-ca Ready
  run_ready_check "Certificate tlm-gateway-wildcard ready" check_condition certificate/tlm-gateway-wildcard Ready "${GATEWAY_NAMESPACE}"
  run_check "Certificate tlm-gateway-wildcard is *.${ROOT_DOMAIN} from ${WILDCARD_ISSUER}" check_wildcard_certificate
  if [[ "${WILDCARD_ISSUER}" != platform-ca ]]; then
    run_ready_check "ClusterIssuer ${WILDCARD_ISSUER} ready" check_condition "clusterissuer/${WILDCARD_ISSUER}" Ready
    run_ready_check "Envoy serves a $([[ "${ACME_STAGING}" -eq 1 ]] && echo "Let's Encrypt staging" || echo "Let's Encrypt production") certificate for *.${ROOT_DOMAIN}" check_served_acme_certificate
  fi
  run_ready_check "Certificate tlm-gateway-client ready" check_condition certificate/tlm-gateway-client Ready "${GATEWAY_NAMESPACE}"
  run_check "Certificate tlm-gateway-client is client auth from platform-ca" check_gateway_client_certificate
  run_check "EnvoyProxy tlm-proxy presents tlm-gateway-client-tls, TLS 1.3 minimum" check_envoyproxy_backend_tls
  run_check "HTTP ${CHECK_URL} returns 404" check_gateway_http_404
  run_check "HTTPS ${CHECK_HTTPS_URL} returns 404" check_gateway_https_404
  local obs
  for obs in kps-operator kps-grafana kps-kube-state-metrics; do
    run_ready_check "${obs} available" check_deployment_available "${OBSERVABILITY_NAMESPACE}" "${obs}"
  done
  run_ready_check "Prometheus kps-prometheus available" check_condition prometheus/kps-prometheus Available "${OBSERVABILITY_NAMESPACE}"
  run_ready_check "Tempo ready" check_statefulset_ready "${OBSERVABILITY_NAMESPACE}" tempo
  run_ready_check "otel-collector available" check_deployment_available "${OBSERVABILITY_NAMESPACE}" otel-collector
  run_ready_check "Prometheus target otel-collector up" check_prometheus_target_up
  run_ready_check "Prometheus target envoy-proxy up" check_prometheus_envoy_target_up
  run_ready_check "mailpit available" check_deployment_available "${MAIL_NAMESPACE}" mailpit
  run_check "Service mailpit exposes smtp 1025 and http 8025" check_mailpit_service_ports
  run_check "NetworkPolicies default-deny and allow-smtp-from-tenants in ${MAIL_NAMESPACE}" check_mailpit_policies
  run_check "SMTP probe accepted, found once through the Mailpit API, deleted" check_mailpit_smtp_probe
  run_check "no HTTPRoute or Ingress routes to Mailpit" check_mailpit_unrouted
  run_check "CoreDNS answers localdomain NXDOMAIN and a relative name resolves, each within 1s" check_coredns_localdomain
  local crd
  for crd in "${CRD_NAMES[@]}"; do
    run_ready_check "CRD ${crd} established" check_crd_established "${crd}"
  done
  run_ready_check "cnpg-controller-manager available" check_deployment_available "${CNPG_NAMESPACE}" cnpg-controller-manager
  for crd in clusters.postgresql.cnpg.io databases.postgresql.cnpg.io; do
    run_ready_check "CRD ${crd} established" check_crd_established "${crd}"
  done
  run_check "cnpg-controller-manager image tag ${CNPG_VERSION}" check_cnpg_image_version
  run_check "CNPG webhook configurations exist" check_cnpg_webhooks
  run_ready_check "tlm-extended-namespace-operator available" check_deployment_available "${OPERATOR_NAMESPACE}" tlm-extended-namespace-operator
  run_ready_check "tlm-tenant-operator available" check_deployment_available "${OPERATOR_NAMESPACE}" tlm-tenant-operator
  run_ready_check "tlm-extended-namespace-operator has a leader" check_operator_leader tlm-extended-namespace-operator extended-namespace.tlm.quantaspace.com
  run_ready_check "tlm-tenant-operator has a leader" check_operator_leader tlm-tenant-operator tenant.tlm.quantaspace.com
  local cert
  for cert in tlm-tenant-operator-ca tlm-tenant-operator-serving; do
    run_ready_check "Certificate ${cert} ready" check_condition "certificate/${cert}" Ready "${OPERATOR_NAMESPACE}"
  done
  run_check "ValidatingWebhookConfiguration ${WEBHOOK_CONFIG} has both webhooks with a caBundle" check_webhook_ca_bundles
  run_ready_check "Service ${WEBHOOK_SERVICE} has a ready webhook endpoint" check_webhook_endpoints
  run_check "Tenant probe denied by ${TENANT_WEBHOOK}" check_probe_denied denied_tenant_probe "${TENANT_PROBE_DENIAL}"
  run_check "ServiceBlueprint probe denied by ${BLUEPRINT_WEBHOOK}" check_probe_denied denied_blueprint_probe "${BLUEPRINT_PROBE_DENIAL}"
  run_check "valid Tenant probe admitted" check_probe_admitted
  run_check "ServiceBlueprint targets are served" check_blueprint_targets
  if [[ "${FAILED}" -ne 0 ]]; then
    echo "platform-check: FAILED"
    exit 1
  fi
  echo "platform-check: all checks passed"
}

# Sourcing the file defines the checks without running any (hack/tenant-e2e.sh --self-test).
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
