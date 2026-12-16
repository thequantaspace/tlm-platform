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

# Checks per-package statement coverage in cover.out (written by `make test`) against
# hack/coverage-floors.txt, and prints one row per package.
# Usage: hack/coverage-floor.sh [cover.out] [floors.txt]
# We leave out zz_generated.deepcopy.go and every main.go: they are generated code and wiring.
# It exits 1 when a package is below its floor, when a package has no floor, or when a floor names
# a package that cover.out doesn't hold; 2 on a usage error.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COVER="${1:-${ROOT}/cover.out}"
FLOORS="${2:-${ROOT}/hack/coverage-floors.txt}"

for f in "${COVER}" "${FLOORS}"; do
  [[ -r "${f}" ]] || { echo "coverage-floor: cannot read ${f}" >&2; exit 2; }
done
MODULE="$(awk '$1 == "module" { print $2; exit }' "${ROOT}/go.mod")"
[[ -n "${MODULE}" ]] || { echo "coverage-floor: no module line in ${ROOT}/go.mod" >&2; exit 2; }

# A block can appear more than once in a profile; we count it once, as covered if any run covered it.
awk -v module="${MODULE}/" '
  FNR == NR {
    if ($0 ~ /^[[:space:]]*(#|$)/) next
    floor[$1] = $2 + 0
    next
  }
  FNR == 1 && /^mode:/ { next }
  {
    split($1, loc, ":")
    file = loc[1]
    if (file ~ /\/zz_generated\.deepcopy\.go$/ || file ~ /\/main\.go$/) next
    if (index(file, module) != 1) next
    pkg = substr(file, length(module) + 1)
    sub(/\/[^\/]+$/, "", pkg)
    if (!($1 in stmts)) { stmts[$1] = $2; pkgOf[$1] = pkg }
    if ($3 > 0) hit[$1] = 1
  }
  END {
    for (b in stmts) {
      total[pkgOf[b]] += stmts[b]
      if (b in hit) covered[pkgOf[b]] += stmts[b]
    }
    for (p in floor) if (!(p in total)) total[p] = -1
    n = 0
    for (p in total) names[++n] = p
    # Insertion sort keeps this portable across awk implementations.
    for (i = 2; i <= n; i++) { v = names[i]; for (j = i - 1; j > 0 && names[j] > v; j--) names[j + 1] = names[j]; names[j + 1] = v }

    printf "%-50s %9s %10s %7s  %s\n", "PACKAGE", "COVERAGE", "STATEMENTS", "FLOOR", "RESULT"
    misses = 0
    for (i = 1; i <= n; i++) {
      p = names[i]
      if (total[p] < 0) {
        printf "%-50s %9s %10s %7.1f  %s\n", p, "-", "-", floor[p], "MISS (not in the profile)"
        misses++
        continue
      }
      # We round down to 0.1, so the printed value is the one compared.
      pct = total[p] ? int(covered[p] * 1000 / total[p]) / 10 : 100
      stm = sprintf("%d/%d", covered[p], total[p])
      if (!(p in floor)) {
        printf "%-50s %8.1f%% %10s %7s  %s\n", p, pct, stm, "-", "MISS (no floor)"
        misses++
      } else if (pct < floor[p]) {
        printf "%-50s %8.1f%% %10s %7.1f  %s\n", p, pct, stm, floor[p], "MISS"
        misses++
      } else {
        printf "%-50s %8.1f%% %10s %7.1f  %s\n", p, pct, stm, floor[p], "ok"
      }
    }
    if (misses) { printf "coverage-floor: %d package(s) missed\n", misses; exit 1 }
    print "coverage-floor: every package meets its floor"
  }
' "${FLOORS}" "${COVER}"
