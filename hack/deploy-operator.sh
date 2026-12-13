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

# Builds operator <name>, loads the image into the kind cluster and applies config/<name>.
# Usage: hack/deploy-operator.sh <name>      (for example: extended-namespace)
# The image tag is the first 12 hex digits of the image ID, so an unchanged build deploys
# nothing new. Safe to rerun.
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-tlm}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-300s}"
# Default host: the Docker bridge resolver on this VM refuses Go's DNS queries, so "go mod download" fails on the bridge.
DOCKER_BUILD_NETWORK="${DOCKER_BUILD_NETWORK:-host}"
OPERATOR_NAMESPACE="tlm-system"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTEXT="kind-${CLUSTER_NAME}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
k() { kubectl --context "${CONTEXT}" "$@"; }

usage() { die "usage: hack/deploy-operator.sh <name>"; }

# Builds the dev image. Prints nothing; the build log goes to stderr.
# Build containers use ${DOCKER_BUILD_NETWORK}; nothing from the host is mounted.
build_image() {
  local name="$1"
  docker build --network "${DOCKER_BUILD_NETWORK}" -f "${ROOT}/operators/${name}/Dockerfile" -t "tlm-${name}-operator:dev" "${ROOT}" >&2
}

# Prints the first 12 hex digits of the dev image's ID as the content tag. The image ID is a hash
# of the build output, so an unchanged build keeps its tag.
content_tag() {
  local name="$1" id
  id="$(docker image inspect "tlm-${name}-operator:dev" --format '{{.Id}}')"
  id="${id#sha256:}"
  printf 'tlm-%s-operator:%s' "${name}" "${id:0:12}"
}

# True when every kind node already has the image.
image_on_all_nodes() {
  local image="$1" node
  local nodes
  # "kind get nodes" exits 0 with no output for a cluster that does not exist, so we check for that.
  nodes="$(kind get nodes --name "${CLUSTER_NAME}")"
  [[ -n "${nodes}" ]] || die "kind cluster '${CLUSTER_NAME}' has no nodes; check CLUSTER_NAME and that the cluster is up"
  while read -r node; do
    docker exec "${node}" crictl inspecti "docker.io/library/${image}" >/dev/null 2>&1 || return 1
  done <<<"${nodes}"
}

# Tags the dev image with the content tag and loads it into kind. A rerun with an unchanged image
# does nothing. The normal path is a plain "kind load". The legacy docker builder with the
# containerd image store leaves layer blobs out of "docker save", which can still exit 0, so a
# load only counts when the image is on every node afterwards. Otherwise we fall back to a
# flattened copy (docker export | docker import) that saves cleanly; it keeps the user and
# entrypoint but drops Env, WorkingDir and labels.
load_image() {
  local name="$1" image="$2" container platform
  if image_on_all_nodes "${image}"; then
    log "${image} is already on every kind node"
    return
  fi
  docker tag "tlm-${name}-operator:dev" "${image}"
  if kind load docker-image "${image}" --name "${CLUSTER_NAME}" && image_on_all_nodes "${image}"; then
    return
  fi
  log "kind load did not leave ${image} on every node (docker save of this build lacks layer blobs); flattening the image and loading that instead"
  platform="$(docker image inspect "tlm-${name}-operator:dev" --format '{{.Os}}/{{.Architecture}}')"
  container="$(docker create "tlm-${name}-operator:dev")"
  docker export "${container}" |
    docker import --platform "${platform}" \
      --change 'USER 65532:65532' --change 'ENTRYPOINT ["/manager"]' - "${image}" >/dev/null
  docker rm "${container}" >/dev/null
  kind load docker-image "${image}" --name "${CLUSTER_NAME}"
  image_on_all_nodes "${image}" || die "${image} is not on every kind node after the flattened load"
}

apply_manifests() {
  local name="$1" image="$2" rendered
  rendered="$(kubectl kustomize "${ROOT}/config/${name}")"
  grep -q "image: tlm-${name}-operator:dev" <<<"${rendered}" ||
    die "config/${name} has no image tlm-${name}-operator:dev to replace"
  sed "s|image: tlm-${name}-operator:dev|image: ${image}|" <<<"${rendered}" |
    k apply --server-side --force-conflicts -f -
}

main() {
  [[ $# -eq 1 ]] || usage
  local name="$1" image
  [[ -f "${ROOT}/operators/${name}/Dockerfile" ]] || die "operators/${name}/Dockerfile not found"
  [[ -d "${ROOT}/config/${name}" ]] || die "config/${name} not found"
  log "building tlm-${name}-operator"
  build_image "${name}"
  image="$(content_tag "${name}")"
  log "loading ${image} into kind cluster ${CLUSTER_NAME}"
  load_image "${name}" "${image}"
  log "applying config/${name}"
  apply_manifests "${name}" "${image}"
  k -n "${OPERATOR_NAMESPACE}" rollout status "deploy/tlm-${name}-operator" --timeout="${WAIT_TIMEOUT}"
}

main "$@"
