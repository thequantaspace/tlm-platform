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

# Installs the TLM platform on a local kind cluster. Safe to rerun.
# Each step is one function; later milestones add a function and one line in main().
#
# Usage: hack/platform-up.sh [--render-only]
#   --render-only   print the Gateway TLS manifests and the Mailpit manifests this environment would
#                   apply, then exit. It needs no cluster, so we can diff the default against an opt-in setup.
#
# Root domain and public certificate (ADR 0001 decisions 23 and 37). All unset by default:
#   TLM_ROOT_DOMAIN               tenant hosts are <subdomain>.<root>; default 127.0.0.1.nip.io.
#                                 The Gateway listeners, the wildcard Certificate and the tenant
#                                 operator follow it.
#   TLM_ACME_EMAIL                with TLM_CLOUDFLARE_TOKEN_SECRET, enables the Cloudflare DNS-01
#   TLM_CLOUDFLARE_TOKEN_SECRET   ClusterIssuer tlm-acme-cloudflare and issues the wildcard from it.
#                                 The second names a Secret in platform-pki that we never read.
#                                 Setting only one of the two is an error.
#   TLM_ACME_SERVER               ACME directory; default Let's Encrypt production. A change between
#                                 runs deletes the Secret tlm-gateway-wildcard-tls so the wildcard is
#                                 reissued by the new server.
# Without the two ACME variables, platform-ca issues the wildcard, as it always has.
#
# Secrets from GCP Secret Manager, for a person whose values live there (format
# projects/<project>/secrets/<name>; the latest version is read). We never print, store or pass the
# values as arguments: the token goes from the pipe into the cluster Secret, the email into a shell
# variable that we never echo. --render-only does not call gcloud and prints the email as <redacted>.
#   TLM_CLOUDFLARE_TOKEN_GCP_SECRET  creates the token Secret in platform-pki when it is missing; an
#                                    existing Secret is left alone. TLM_CLOUDFLARE_TOKEN_SECRET then
#                                    defaults to cloudflare-api-token.
#   TLM_ACME_EMAIL_GCP_SECRET        the ACME account email, in place of TLM_ACME_EMAIL.
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-tlm}"
CALICO_VERSION="v3.33.1"
ENVOY_GATEWAY_VERSION="v1.10.1"
ENVOY_GATEWAY_CHART="oci://docker.io/envoyproxy/gateway-helm"
ENVOY_GATEWAY_NAMESPACE="envoy-gateway-system"
CERT_MANAGER_VERSION="v1.21.3"
CERT_MANAGER_CHART="oci://quay.io/jetstack/charts/cert-manager"
PKI_NAMESPACE="platform-pki"
KPS_VERSION="96.2.1"
KPS_CHART="oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack"
TEMPO_VERSION="3.2.2"
TEMPO_CHART="oci://ghcr.io/grafana-community/helm-charts/tempo"
OTEL_COLLECTOR_VERSION="0.184.3"
OTEL_COLLECTOR_CHART="oci://ghcr.io/open-telemetry/opentelemetry-helm-charts/opentelemetry-collector"
OBSERVABILITY_NAMESPACE="platform-observability"
MAIL_NAMESPACE="platform-mail"
CNPG_VERSION="1.31.0"
CNPG_URL="https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v${CNPG_VERSION}/cnpg-${CNPG_VERSION}.yaml"
CNPG_NAMESPACE="cnpg-system"
PROMETHEUS_TARGET_QUERY='up{namespace="platform-observability",service="otel-collector"} == 1'
WAIT_TIMEOUT="${WAIT_TIMEOUT:-300s}"
DEFAULT_ROOT_DOMAIN="127.0.0.1.nip.io"
TLM_ROOT_DOMAIN="${TLM_ROOT_DOMAIN:-${DEFAULT_ROOT_DOMAIN}}"
TLM_ACME_EMAIL="${TLM_ACME_EMAIL:-}"
TLM_ACME_EMAIL_GCP_SECRET="${TLM_ACME_EMAIL_GCP_SECRET:-}"
TLM_CLOUDFLARE_TOKEN_GCP_SECRET="${TLM_CLOUDFLARE_TOKEN_GCP_SECRET:-}"
TLM_CLOUDFLARE_TOKEN_SECRET="${TLM_CLOUDFLARE_TOKEN_SECRET:-}"
if [[ -z "${TLM_CLOUDFLARE_TOKEN_SECRET}" && -n "${TLM_CLOUDFLARE_TOKEN_GCP_SECRET}" ]]; then
  TLM_CLOUDFLARE_TOKEN_SECRET="cloudflare-api-token"
fi
TLM_ACME_SERVER="${TLM_ACME_SERVER:-https://acme-v02.api.letsencrypt.org/directory}"
ACME_ISSUER="tlm-acme-cloudflare"
WILDCARD_SECRET="tlm-gateway-wildcard-tls"
REDACTED_EMAIL="<redacted>"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTEXT="kind-${CLUSTER_NAME}"
CALICO_URL="https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/calico.yaml"
GATEWAY_DIR="${ROOT}/deploy/platform/gateway"
MAIL_DIR="${ROOT}/deploy/platform/mail"
DASHBOARDS_DIR="${ROOT}/deploy/platform/observability/dashboards"
ACME_TEMPLATE="${ROOT}/deploy/platform/pki/acme/cloudflare-clusterissuer.yaml"
COREDNS_BLOCK="${ROOT}/deploy/kind/coredns-localdomain.conf"
CRD_NAMES=(
  tenants.tlm.quantaspace.com
  extendednamespaces.tlm.quantaspace.com
  serviceblueprints.tlm.quantaspace.com
)

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
k() { kubectl --context "${CONTEXT}" "$@"; }

preflight() {
  command -v kind >/dev/null || die "kind is not on PATH"
  command -v kubectl >/dev/null || die "kubectl is not on PATH"
  command -v helm >/dev/null || die "helm is not on PATH"
  command -v docker >/dev/null || die "docker is not on PATH"
  command -v openssl >/dev/null || die "openssl is not on PATH"
  docker info >/dev/null 2>&1 ||
    die "Docker is not reachable; log out and back in so your user is in the docker group"
  [[ -d "${ROOT}/config/crd/bases" ]] || die "config/crd/bases is missing; run 'make manifests'"
}

# A cluster created from an older deploy/kind/cluster.yaml lacks the host port mappings.
require_host_ports() {
  local ports port
  ports="$(docker port "${CLUSTER_NAME}-control-plane" 2>/dev/null || true)"
  for port in 30080 30443; do
    grep -q "^${port}/tcp -> " <<<"${ports}" ||
      die "kind cluster ${CLUSTER_NAME} does not publish node port ${port}; it predates deploy/kind/cluster.yaml. Run 'make platform-down' and retry"
  done
}

create_cluster() {
  if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
    log "kind cluster ${CLUSTER_NAME} exists; reusing it"
    require_host_ports
    # Restores the kind-${CLUSTER_NAME} context if it was removed from kubeconfig.
    kind export kubeconfig --name "${CLUSTER_NAME}"
    return
  fi
  log "creating kind cluster ${CLUSTER_NAME}"
  kind create cluster --name "${CLUSTER_NAME}" --config "${ROOT}/deploy/kind/cluster.yaml"
}

install_calico() {
  log "installing Calico ${CALICO_VERSION}"
  # Server-side apply: Calico's CRDs exceed the client-side annotation size limit.
  k apply --server-side --force-conflicts -f "${CALICO_URL}"
  k -n kube-system rollout status ds/calico-node --timeout="${WAIT_TIMEOUT}"
  k -n kube-system rollout status deploy/calico-kube-controllers --timeout="${WAIT_TIMEOUT}"
  k wait --for=condition=Ready nodes --all --timeout="${WAIT_TIMEOUT}"
}

# --- CoreDNS: answer kind's host search domain locally ------------------------------------------

# Prints a Corefile (read on stdin) without our block, so a rerun replaces the block, never adds a
# second one.
strip_coredns_block() {
  awk '/^# BEGIN tlm localdomain$/ {skip=1} !skip {print} /^# END tlm localdomain$/ {skip=0}'
}

# Prints the Corefile we want: the current one (stdin) without our block, one blank line, then
# the block. Command substitution drops trailing newlines, so a rerun renders the same text.
render_corefile() {
  local base
  base="$(strip_coredns_block)"
  printf '%s\n\n%s\n' "${base}" "$(cat "${COREDNS_BLOCK}")"
}

# kind's nodes copy the host's resolv.conf search domain (localdomain) into every pod's search
# list. With ndots:5 a relative name tries it last, and CoreDNS forwarded it upstream, where it
# could wait out a timeout. We add a server block that answers that zone with NXDOMAIN. Kind
# only: the charts stay untouched. A rerun with the block in place changes nothing and restarts
# nothing.
configure_coredns() {
  log "making CoreDNS answer localdomain locally"
  local current desired
  current="$(k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')"
  desired="$(render_corefile <<<"${current}")"
  if [[ "${current}" == "${desired}" ]]; then
    log "CoreDNS already answers localdomain; unchanged"
    return
  fi
  k -n kube-system create configmap coredns --from-literal=Corefile="${desired}" \
    --dry-run=client -o yaml | k apply --server-side --force-conflicts --field-manager=tlm-platform-up -f -
  # The reload plugin would pick it up within about a minute; a restart makes it take effect now.
  k -n kube-system rollout restart deploy/coredns
  k -n kube-system rollout status deploy/coredns --timeout="${WAIT_TIMEOUT}"
}

install_envoy_gateway() {
  log "installing Envoy Gateway ${ENVOY_GATEWAY_VERSION}"
  # The chart also installs the Gateway API and Envoy Gateway CRDs.
  helm --kube-context "${CONTEXT}" upgrade --install eg "${ENVOY_GATEWAY_CHART}" \
    --version "${ENVOY_GATEWAY_VERSION}" --namespace "${ENVOY_GATEWAY_NAMESPACE}" --create-namespace \
    --wait --timeout "${WAIT_TIMEOUT}"
  k -n "${ENVOY_GATEWAY_NAMESPACE}" wait --for=condition=Available deploy/envoy-gateway \
    --timeout="${WAIT_TIMEOUT}"
}

# --- Root domain and the optional Cloudflare issuer -------------------------------------------

has_email_source() { [[ -n "${TLM_ACME_EMAIL}" || -n "${TLM_ACME_EMAIL_GCP_SECRET}" ]]; }

acme_enabled() { has_email_source && [[ -n "${TLM_CLOUDFLARE_TOKEN_SECRET}" ]]; }

# Splits projects/<project>/secrets/<name> into "<project> <name>", or returns 1.
parse_gcp_secret() {
  [[ "$1" =~ ^projects/([a-z][-a-z0-9]{4,28}[a-z0-9])/secrets/([A-Za-z0-9_-]{1,255})$ ]] || return 1
  printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}

# Fails before we touch anything. The values end up in sed replacements, so the patterns also
# keep out the characters sed would treat specially there (|, & and backslash).
validate_tls_env() {
  local label='[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?'
  local dns_name="^(${label}\.)+${label}\$" secret_name="^${label}(\.${label})*\$"
  local email='^[^][:space:]@|&\\[]+@[^][:space:]@|&\\[]+$' https_url='^https://[^][:space:]|&\\[]+$'
  [[ "${TLM_ROOT_DOMAIN}" =~ ${dns_name} && ${#TLM_ROOT_DOMAIN} -le 253 ]] ||
    die "TLM_ROOT_DOMAIN '${TLM_ROOT_DOMAIN}' is not a lowercase DNS name"
  if [[ -n "${TLM_ACME_EMAIL}" && -n "${TLM_ACME_EMAIL_GCP_SECRET}" ]]; then
    die "set TLM_ACME_EMAIL or TLM_ACME_EMAIL_GCP_SECRET, not both"
  fi
  if { has_email_source && [[ -z "${TLM_CLOUDFLARE_TOKEN_SECRET}" ]]; } ||
    { ! has_email_source && [[ -n "${TLM_CLOUDFLARE_TOKEN_SECRET}" ]]; }; then
    die "set both an ACME email (TLM_ACME_EMAIL or TLM_ACME_EMAIL_GCP_SECRET) and a Cloudflare token Secret (TLM_CLOUDFLARE_TOKEN_SECRET or TLM_CLOUDFLARE_TOKEN_GCP_SECRET) to enable the Cloudflare issuer, or neither"
  fi
  acme_enabled || return 0
  if [[ -n "${TLM_ACME_EMAIL}" ]]; then
    [[ "${TLM_ACME_EMAIL}" =~ ${email} ]] || die "TLM_ACME_EMAIL is not an email address"
  fi
  local ref
  for ref in "${TLM_ACME_EMAIL_GCP_SECRET}" "${TLM_CLOUDFLARE_TOKEN_GCP_SECRET}"; do
    [[ -z "${ref}" ]] || parse_gcp_secret "${ref}" >/dev/null ||
      die "GCP secret reference must look like projects/<project>/secrets/<name>"
  done
  [[ "${TLM_CLOUDFLARE_TOKEN_SECRET}" =~ ${secret_name} && ${#TLM_CLOUDFLARE_TOKEN_SECRET} -le 253 ]] ||
    die "TLM_CLOUDFLARE_TOKEN_SECRET must be a Secret name"
  [[ "${TLM_ACME_SERVER}" =~ ${https_url} ]] || die "TLM_ACME_SERVER must be an https URL"
}

# Replaces the default root domain in a gateway manifest, after checking the literal is there,
# the same way deploy-operator.sh matches the image line. The default renders the file unchanged.
render_root_domain() {
  local file="$1" pattern="\"\\*\\.${DEFAULT_ROOT_DOMAIN//./\\.}\""
  grep -q "${pattern}" "${file}" || die "${file} has no \"*.${DEFAULT_ROOT_DOMAIN}\" to replace"
  sed "s|${pattern}|\"*.${TLM_ROOT_DOMAIN}\"|" "${file}"
}

# The wildcard Certificate for the HTTPS listener: platform-ca by default, the ACME issuer when enabled.
render_wildcard_certificate() {
  local file="${GATEWAY_DIR}/wildcard-certificate.yaml"
  if ! acme_enabled; then
    render_root_domain "${file}"
    return
  fi
  grep -q '^    name: platform-ca$' "${file}" || die "${file} has no issuerRef name platform-ca to replace"
  render_root_domain "${file}" | sed "s|^    name: platform-ca$|    name: ${ACME_ISSUER}|"
}

# Takes the email to write; --render-only passes the redacted placeholder. Bash replaces the
# placeholders itself, so the email never becomes a process argument.
render_acme_issuer() {
  local manifest
  manifest="$(<"${ACME_TEMPLATE}")"
  manifest="${manifest//'${TLM_ACME_SERVER}'/${TLM_ACME_SERVER}}"
  manifest="${manifest//'${TLM_ACME_EMAIL}'/$1}"
  manifest="${manifest//'${TLM_CLOUDFLARE_TOKEN_SECRET}'/${TLM_CLOUDFLARE_TOKEN_SECRET}}"
  printf '%s\n' "${manifest}"
}

# Everything install_gateway applies, as one multi-document stream.
render_gateway_manifests() {
  render_root_domain "${GATEWAY_DIR}/gateway.yaml"
  printf -- '---\n'
  cat "${GATEWAY_DIR}/client-certificate.yaml"
  printf -- '---\n'
  render_wildcard_certificate
}

render_only() {
  validate_tls_env
  if acme_enabled; then
    render_acme_issuer "${REDACTED_EMAIL}"
    printf -- '---\n'
  fi
  render_gateway_manifests
  printf -- '---\n'
  render_mail_manifests
}

render_mail_manifests() { kubectl kustomize "${MAIL_DIR}"; }

# Prints the latest version of a GCP secret on stdout. Callers pipe it; xtrace must be off.
gcp_secret_value() {
  local project name
  read -r project name <<<"$(parse_gcp_secret "$1")"
  command -v gcloud >/dev/null || die "gcloud is not on PATH"
  gcloud secrets versions access latest --secret="${name}" --project="${project}"
}

# Creates the token Secret from GCP Secret Manager unless a non-empty one exists. The token goes from
# the pipe to the API server: no argument, file, variable or log holds it. A failed pipe can leave an
# empty Secret behind, so we delete it before dying, and an existing empty one counts as missing.
# platform-pki may not exist yet on a fresh cluster, so we create it first.
ensure_token_secret() {
  local name="${TLM_CLOUDFLARE_TOKEN_SECRET}" length
  k get namespace "${PKI_NAMESPACE}" >/dev/null 2>&1 || k create namespace "${PKI_NAMESPACE}"
  if k -n "${PKI_NAMESPACE}" get secret "${name}" -o name >/dev/null 2>&1; then
    # The length of the stored value, never the value.
    length="$(k -n "${PKI_NAMESPACE}" get secret "${name}" -o go-template='{{len (index .data "api-token")}}' 2>/dev/null || echo 0)"
    if [[ "${length}" != 0 ]]; then
      log "Secret ${PKI_NAMESPACE}/${name} exists; leaving it"
      return
    fi
    log "Secret ${PKI_NAMESPACE}/${name} exists but its api-token is empty; recreating it"
    k -n "${PKI_NAMESPACE}" delete secret "${name}" --ignore-not-found >/dev/null
  fi
  [[ -n "${TLM_CLOUDFLARE_TOKEN_GCP_SECRET}" ]] ||
    die "Secret ${PKI_NAMESPACE}/${name} not found; create it with the Cloudflare token under the key api-token, or set TLM_CLOUDFLARE_TOKEN_GCP_SECRET"
  log "creating Secret ${PKI_NAMESPACE}/${name} from GCP Secret Manager"
  local xtrace=0 rc=0
  [[ $- == *x* ]] && xtrace=1
  set +x
  gcp_secret_value "${TLM_CLOUDFLARE_TOKEN_GCP_SECRET}" | tr -d '\r\n' |
    k -n "${PKI_NAMESPACE}" create secret generic "${name}" --from-file=api-token=/dev/stdin >/dev/null || rc=$?
  [[ "${xtrace}" -eq 0 ]] || set -x
  if [[ "${rc}" -ne 0 ]]; then
    k -n "${PKI_NAMESPACE}" delete secret "${name}" --ignore-not-found >/dev/null 2>&1 || true
    die "could not create Secret ${PKI_NAMESPACE}/${name} from GCP (does gcloud have a valid login?)"
  fi
  length="$(k -n "${PKI_NAMESPACE}" get secret "${name}" -o go-template='{{len (index .data "api-token")}}')"
  if [[ "${length}" == 0 ]]; then
    k -n "${PKI_NAMESPACE}" delete secret "${name}" --ignore-not-found >/dev/null
    die "the GCP secret for the Cloudflare token is empty"
  fi
}

# Prints the ACME email: the variable, or the GCP secret read with xtrace off. Never logs it.
resolve_acme_email() {
  if [[ -n "${TLM_ACME_EMAIL}" ]]; then
    printf '%s' "${TLM_ACME_EMAIL}"
    return
  fi
  local xtrace=0 rc=0 value
  [[ $- == *x* ]] && xtrace=1
  set +x
  value="$(gcp_secret_value "${TLM_ACME_EMAIL_GCP_SECRET}" | tr -d '\r\n')" || rc=$?
  [[ "${xtrace}" -eq 0 ]] || set -x
  [[ "${rc}" -eq 0 && -n "${value}" ]] || return 1
  printf '%s' "${value}"
}

# Resolves the email and applies the issuer with xtrace off, so a caller's bash -x never shows the
# address. It dies, without the address, when the email can't be read or is not an address.
apply_acme_issuer() {
  local xtrace=0 rc=0 pattern='^[^][:space:]@|&\\[]+@[^][:space:]@|&\\[]+$' address
  [[ $- == *x* ]] && xtrace=1
  set +x
  if address="$(resolve_acme_email)" && [[ "${address}" =~ ${pattern} ]]; then
    render_acme_issuer "${address}" | k apply --server-side --force-conflicts -f - >/dev/null 2>&1 || rc=$?
  else
    rc=99
  fi
  address=""
  [[ "${xtrace}" -eq 0 ]] || set -x
  [[ "${rc}" -ne 99 ]] || die "could not read a valid ACME email (check TLM_ACME_EMAIL_GCP_SECRET and the gcloud login)"
  [[ "${rc}" -eq 0 ]] || die "could not apply ClusterIssuer ${ACME_ISSUER}"
}

# Applies the Cloudflare issuer when enabled. When the ACME server changed since the last run, we
# delete the wildcard's Secret so cert-manager reissues it from the new server, and wait for that.
install_acme_issuer() {
  acme_enabled || return 0
  log "installing ClusterIssuer ${ACME_ISSUER} (Cloudflare DNS-01, server ${TLM_ACME_SERVER})"
  ensure_token_secret
  local previous
  previous="$(k get "clusterissuer/${ACME_ISSUER}" -o jsonpath='{.spec.acme.server}' 2>/dev/null || true)"
  apply_acme_issuer
  k wait --for=condition=Ready "clusterissuer/${ACME_ISSUER}" --timeout="${WAIT_TIMEOUT}"
  if [[ -n "${previous}" && "${previous}" != "${TLM_ACME_SERVER}" ]]; then
    reissue_wildcard
  fi
}

reissue_wildcard() {
  log "ACME server changed; deleting ${WILDCARD_SECRET} so cert-manager reissues the wildcard"
  k -n "${ENVOY_GATEWAY_NAMESPACE}" delete secret "${WILDCARD_SECRET}" --ignore-not-found >/dev/null
  local deadline=$((SECONDS + ${WAIT_TIMEOUT%s}))
  until k -n "${ENVOY_GATEWAY_NAMESPACE}" get secret "${WILDCARD_SECRET}" -o name >/dev/null 2>&1; do
    ((SECONDS < deadline)) || die "the wildcard was not reissued within ${WAIT_TIMEOUT}"
    sleep 5
  done
}

install_pki() {
  log "installing cert-manager ${CERT_MANAGER_VERSION} and the platform-ca issuer"
  # DNS-01 only: cert-manager checks the TXT record against public resolvers, because the node's
  # resolver chain can cache a negative answer. Without ACME the release is unchanged.
  local dns01_args=()
  if acme_enabled; then
    dns01_args=(--set-json 'extraArgs=["--dns01-recursive-nameservers-only","--dns01-recursive-nameservers=1.1.1.1:53,8.8.8.8:53"]')
  fi
  helm --kube-context "${CONTEXT}" upgrade --install cert-manager "${CERT_MANAGER_CHART}" \
    --version "${CERT_MANAGER_VERSION}" --namespace "${PKI_NAMESPACE}" --create-namespace \
    -f "${ROOT}/deploy/platform/pki/cert-manager-values.yaml" ${dns01_args[@]+"${dns01_args[@]}"} \
    --wait --timeout "${WAIT_TIMEOUT}"
  # By file name: the directory also holds a values file, which is not a manifest.
  k apply --server-side --force-conflicts -f "${ROOT}/deploy/platform/pki/platform-ca.yaml"
  k -n "${PKI_NAMESPACE}" wait --for=condition=Ready certificate/platform-root-ca \
    --timeout="${WAIT_TIMEOUT}"
  k wait --for=condition=Ready clusterissuer/platform-ca --timeout="${WAIT_TIMEOUT}"
  install_acme_issuer
}

install_gateway() {
  log "installing GatewayClass, Gateway, the wildcard certificate for *.${TLM_ROOT_DOMAIN} and the Envoy client certificate"
  # The client certificate first, so the EnvoyProxy never names a Secret that doesn't exist yet.
  k apply --server-side --force-conflicts -f "${GATEWAY_DIR}/client-certificate.yaml"
  k -n "${ENVOY_GATEWAY_NAMESPACE}" wait --for=condition=Ready certificate/tlm-gateway-client \
    --timeout="${WAIT_TIMEOUT}"
  render_gateway_manifests | k apply --server-side --force-conflicts -f -
  k -n "${ENVOY_GATEWAY_NAMESPACE}" wait --for=condition=Ready certificate/tlm-gateway-wildcard \
    --timeout="${WAIT_TIMEOUT}"
  k wait --for=condition=Accepted gatewayclass/tlm --timeout="${WAIT_TIMEOUT}"
  k -n "${ENVOY_GATEWAY_NAMESPACE}" wait --for=condition=Programmed gateway/tlm-gateway \
    --timeout="${WAIT_TIMEOUT}"
}

# Runs the Prometheus target query through the API server's service proxy. Prints the response body.
query_collector_target() {
  local q
  q="$(printf '%s' "${PROMETHEUS_TARGET_QUERY}" | sed -e 's/%/%25/g' -e 's/{/%7B/g' -e 's/}/%7D/g' -e 's/"/%22/g' -e 's/=/%3D/g' -e 's/ /%20/g')"
  k get --raw "/api/v1/namespaces/${OBSERVABILITY_NAMESPACE}/services/kps-prometheus:9090/proxy/api/v1/query?query=${q}"
}

# True when the response is a success with a non-empty result.
collector_target_is_up() {
  local body="$1"
  grep -q '"status":"success"' <<<"${body}" && ! grep -q '"result":\[\]' <<<"${body}"
}

wait_for_collector_target() {
  log "waiting for Prometheus to scrape the Collector"
  local deadline=$((SECONDS + ${WAIT_TIMEOUT%s})) body
  until body="$(query_collector_target 2>/dev/null)" && collector_target_is_up "${body}"; do
    ((SECONDS < deadline)) || die "Prometheus target otel-collector is not up after ${WAIT_TIMEOUT}"
    sleep 5
  done
}

# Installs one observability release: name, chart, version, values file.
helm_observability() {
  helm --kube-context "${CONTEXT}" upgrade --install "$1" "$2" --version "$3" \
    --namespace "${OBSERVABILITY_NAMESPACE}" --create-namespace \
    -f "${ROOT}/deploy/platform/observability/$4" --wait --timeout "${WAIT_TIMEOUT}"
}

# Creates the Grafana admin Secret once. A rerun keeps it, so the password never changes and
# Grafana never restarts. The password goes through a pipe, never an argument or a log.
ensure_grafana_admin_secret() {
  if k -n "${OBSERVABILITY_NAMESPACE}" get secret kps-grafana-admin >/dev/null 2>&1; then
    return
  fi
  local password
  password="$(openssl rand -hex 24)" || die "openssl failed to generate the Grafana admin password"
  [[ -n "${password}" ]] || die "openssl produced an empty Grafana admin password"
  k get namespace "${OBSERVABILITY_NAMESPACE}" >/dev/null 2>&1 || k create namespace "${OBSERVABILITY_NAMESPACE}"
  printf '%s' "${password}" | k -n "${OBSERVABILITY_NAMESPACE}" create secret generic kps-grafana-admin \
    --from-literal=admin-user=admin \
    --from-file=admin-password=/dev/stdin
}

install_observability() {
  ensure_grafana_admin_secret
  log "installing kube-prometheus-stack ${KPS_VERSION}, Tempo ${TEMPO_VERSION}, OpenTelemetry Collector ${OTEL_COLLECTOR_VERSION}"
  helm_observability kps "${KPS_CHART}" "${KPS_VERSION}" kube-prometheus-stack-values.yaml
  # Tempo before the Collector, so the exporter's first connection succeeds.
  helm_observability tempo "${TEMPO_CHART}" "${TEMPO_VERSION}" tempo-values.yaml
  helm_observability otel-collector "${OTEL_COLLECTOR_CHART}" "${OTEL_COLLECTOR_VERSION}" opentelemetry-collector-values.yaml
  # helm --wait does not cover the Prometheus StatefulSet: the operator creates it after Helm returns.
  k -n "${OBSERVABILITY_NAMESPACE}" wait --for=condition=Available prometheus/kps-prometheus \
    --timeout="${WAIT_TIMEOUT}"
  # The shared Envoy proxy's stats, with a tenant label taken from the route's cluster name (brief B7).
  k apply --server-side --force-conflicts -f "${ROOT}/deploy/platform/observability/envoy-proxy-podmonitor.yaml"
  # The TLM dashboards, as ConfigMaps the Grafana sidecar loads.
  k apply --server-side --force-conflicts -k "${DASHBOARDS_DIR}"
  wait_for_collector_target
}

# One shared Mailpit catches every tenant's mail (decision 44). Server-side apply changes nothing on a rerun,
# so the pod keeps running and the stored messages stay.
install_mail() {
  log "installing Mailpit in ${MAIL_NAMESPACE}"
  render_mail_manifests | k apply --server-side --force-conflicts -f -
  k -n "${MAIL_NAMESPACE}" rollout status deploy/mailpit --timeout="${WAIT_TIMEOUT}"
}

install_crds() {
  log "installing TLM CRDs"
  k apply --server-side --force-conflicts -f "${ROOT}/config/crd/bases/"
  local crds=("${CRD_NAMES[@]/#/crd/}")
  k wait --for=condition=Established "${crds[@]}" --timeout="${WAIT_TIMEOUT}"
}

# CloudNativePG is platform infrastructure: the data-store operators of an app create its Clusters.
install_cnpg() {
  log "installing CloudNativePG ${CNPG_VERSION}"
  # Server-side apply: the CRDs exceed the client-side annotation size limit.
  k apply --server-side --force-conflicts -f "${CNPG_URL}"
  k -n "${CNPG_NAMESPACE}" wait --for=condition=Available deploy/cnpg-controller-manager \
    --timeout="${WAIT_TIMEOUT}"
  k wait --for=condition=Established crd/clusters.postgresql.cnpg.io crd/databases.postgresql.cnpg.io \
    --timeout="${WAIT_TIMEOUT}"
  # Needs the PodMonitor CRD from kube-prometheus-stack, which install_observability has installed.
  k apply --server-side --force-conflicts -f "${ROOT}/deploy/platform/observability/cnpg-podmonitor.yaml"
}

# Installs CloudNativePG, then builds the operator images, loads them into kind and applies config/<name>.
# deploy-operator.sh tenant returns only when the API server reaches the tenant operator's webhooks,
# so we report success, and the Nexus catalog may be applied, only after that. The webhook's
# Certificates need cert-manager and its cainjector (install_pki) and its ServiceMonitor needs the
# Prometheus CRDs (install_observability); main() installs both first.
install_operators() {
  install_cnpg
  log "installing the TLM operators"
  "${ROOT}/hack/deploy-operator.sh" extended-namespace
  TLM_ROOT_DOMAIN="${TLM_ROOT_DOMAIN}" "${ROOT}/hack/deploy-operator.sh" tenant
}

main() {
  if [[ "${1:-}" == "--render-only" ]]; then
    render_only
    return
  fi
  [[ $# -eq 0 ]] || die "usage: hack/platform-up.sh [--render-only]"
  validate_tls_env
  preflight
  create_cluster
  install_calico
  configure_coredns
  install_envoy_gateway
  install_pki
  # Observability before the gateway: the EnvoyProxy's tracing backendRef needs the Collector Service
  # with ready endpoints, or Envoy Gateway leaves the Gateway Accepted=False (InvalidParameters).
  install_observability
  install_mail
  install_gateway
  install_crds
  install_operators
  log "running platform-check"
  # The check needs to know the mode and the server, never the email.
  CLUSTER_NAME="${CLUSTER_NAME}" TLM_ROOT_DOMAIN="${TLM_ROOT_DOMAIN}" TLM_ACME_SERVER="${TLM_ACME_SERVER}" \
    TLM_ACME_ENABLED="$(acme_enabled && echo 1 || echo 0)" \
    TLM_CLOUDFLARE_TOKEN_SECRET="${TLM_CLOUDFLARE_TOKEN_SECRET}" "${ROOT}/hack/platform-check.sh"
}

# Sourced by the self-test, which calls single functions.
[[ "${BASH_SOURCE[0]}" != "$0" ]] || main "$@"
