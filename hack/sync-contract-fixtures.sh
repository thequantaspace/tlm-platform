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

# Copies the blueprint contract from a nexus checkout into the tenant operator's testdata, or checks it.
# Usage: hack/sync-contract-fixtures.sh [--check]     (NEXUS_DIR defaults to ../nexus)
# The copy is byte for byte: nexus blueprints/*.yaml, tests/blueprints/{plans,tenants}.yaml and
# tests/blueprints/golden/*.yaml. SOURCE records the nexus commit. --check compares every file and
# fails on a difference, a missing file or an extra file, and changes nothing.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NEXUS_DIR="${NEXUS_DIR:-${ROOT}/../nexus}"
DEST="${ROOT}/operators/tenant/internal/blueprint/testdata/contract"

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Prints "<relative destination path> <absolute source path>" for every contract file, sorted.
sources() {
  local f
  for f in "${NEXUS_DIR}"/blueprints/*.yaml; do printf 'blueprints/%s %s\n' "$(basename "$f")" "$f"; done
  printf 'plans.yaml %s\n' "${NEXUS_DIR}/tests/blueprints/plans.yaml"
  printf 'tenants.yaml %s\n' "${NEXUS_DIR}/tests/blueprints/tenants.yaml"
  for f in "${NEXUS_DIR}"/tests/blueprints/golden/*.yaml; do printf 'golden/%s %s\n' "$(basename "$f")" "$f"; done
}

# Prints the relative paths of the copied files, sorted, without SOURCE.
copied() {
  [[ -d "${DEST}" ]] || return 0
  (cd "${DEST}" && find . -type f ! -name SOURCE | sed 's|^\./||' | LC_ALL=C sort)
}

source_commit() {
  local commit dirty=""
  commit="$(git -C "${NEXUS_DIR}" rev-parse HEAD 2>/dev/null || echo unknown)"
  if [[ -n "$(git -C "${NEXUS_DIR}" status --porcelain -- blueprints tests/blueprints 2>/dev/null)" ]]; then
    dirty=" (with uncommitted changes)"
  fi
  printf 'nexus %s%s\n' "${commit}" "${dirty}"
}

check() {
  local bad=0 rel src want
  want="$(sources | cut -d' ' -f1 | LC_ALL=C sort)"
  while read -r rel src; do
    if [[ ! -f "${DEST}/${rel}" ]]; then
      printf 'MISSING %s\n' "${rel}"; bad=1
    elif ! cmp -s "${src}" "${DEST}/${rel}"; then
      printf 'DRIFT   %s\n' "${rel}"; bad=1
    else
      printf 'ok      %s\n' "${rel}"
    fi
  done < <(sources)
  while read -r rel; do
    [[ -n "${rel}" ]] || continue
    grep -qxF "${rel}" <<<"${want}" || { printf 'EXTRA   %s\n' "${rel}"; bad=1; }
  done < <(copied)
  ((bad == 0)) || die "contract fixtures differ from ${NEXUS_DIR}; run hack/sync-contract-fixtures.sh"
  log "contract fixtures match ${NEXUS_DIR}"
}

sync() {
  local rel src
  rm -rf "${DEST}"
  mkdir -p "${DEST}/blueprints" "${DEST}/golden"
  while read -r rel src; do
    cp "${src}" "${DEST}/${rel}"
  done < <(sources)
  source_commit >"${DEST}/SOURCE"
  log "copied $(copied | wc -l | tr -d ' ') files from ${NEXUS_DIR} ($(cat "${DEST}/SOURCE"))"
}

main() {
  [[ -d "${NEXUS_DIR}/blueprints" && -d "${NEXUS_DIR}/tests/blueprints/golden" ]] ||
    die "${NEXUS_DIR} is not a nexus checkout; set NEXUS_DIR"
  case "${1:-}" in
    --check) check ;;
    "") sync ;;
    *) die "usage: hack/sync-contract-fixtures.sh [--check]" ;;
  esac
}

main "$@"
