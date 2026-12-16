#!/usr/bin/env bash
# Copyright 2026 The TLM Authors
# SPDX-License-Identifier: Apache-2.0
#
# Milestone 9, AC 13: collect the Helm operators' and CloudNativePG's view of one tenant namespace's teardown,
# and show that every app finalizer in it cleared with at most one logged error per object and no retry loop.
# It only reads the cluster. The caller deletes the Tenant between the two calls:
#
#   hack/e2e/m09-collect-teardown-logs.sh start  tenant-<t> <workdir>
#   kubectl delete tenant <t> --wait=false
#   hack/e2e/m09-collect-teardown-logs.sh finish tenant-<t> <workdir> <evidence-file>
#
# start records every object in the namespace that carries a finalizer, and follows the CNPG instance manager's
# log in each Postgres pod of the namespace: CNPG removes cnpg.io/deleteDatabase from there, and those pods and
# their logs go with the namespace. finish samples those objects every second until the namespace is gone,
# reads the Helm operators' (nine with search) and the CNPG operator's logs since start, stops the followers, and appends the
# timeline, the log excerpts and one PASS or FAIL line per object to the evidence file. It exits non-zero on any
# FAIL. Evidence lines carry only times, levels, messages, kinds and names; Helm values never reach these logs.
#
# Verdicts. We sort each object's error lines into two classes:
# - terminating: a create refused because the namespace "is being terminated", and an optimistic-lock status
#   conflict ("the object has been modified") after such a refusal. The namespace sweep deletes a release's
#   dependents, watchDependentResources makes the Helm operator try to recreate them, and the API server refuses.
#   That is expected while the namespace terminates, and it stops once the uninstall finalizer runs.
# - other: every other error line.
# An object passes when its finalizers cleared (it is gone), other <= MAX_ERRORS_PER_OBJECT,
# terminating <= MAX_TERMINATING_ERRORS_PER_OBJECT, and no error of either class comes after its finalizer cleared
# (after the operator's last "Removing finalizer" line, or, without one, after the sample that saw it gone).
# An error after the clear means the operator kept reconciling a finished object: a loop.
#
#   hack/e2e/m09-collect-teardown-logs.sh reclassify <evidence-file>
#
# reruns only the verdicts on the last teardown section of an evidence file, from its saved object list, timeline
# and excerpts, without touching the cluster. It prints to stdout and appends nothing.
#
#   hack/e2e/m09-collect-teardown-logs.sh excerpt <json-log> <namespace>
#
# prints the excerpt lines finish would take from one operator log (the self-test runs it on a fixture).
#
# Env: KUBE_CONTEXT (kind-tlm), NEXUS_NAMESPACE (nexus-system), CNPG_NAMESPACE (cnpg-system),
#      TEARDOWN_TIMEOUT_S (300), MAX_ERRORS_PER_OBJECT (1), MAX_TERMINATING_ERRORS_PER_OBJECT (10).
set -euo pipefail

CONTEXT="${KUBE_CONTEXT:-kind-tlm}"
NEXUS_NS="${NEXUS_NAMESPACE:-nexus-system}"
CNPG_NS="${CNPG_NAMESPACE:-cnpg-system}"
TIMEOUT_S="${TEARDOWN_TIMEOUT_S:-300}"
MAX_ERRORS="${MAX_ERRORS_PER_OBJECT:-1}"
MAX_TERMINATING="${MAX_TERMINATING_ERRORS_PER_OBJECT:-10}"
HELM_FINALIZER=helm.sdk.operatorframework.io/uninstall-release
CNPG_FINALIZER=cnpg.io/deleteDatabase

k() { kubectl --context "${CONTEXT}" --request-timeout=30s "$@"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
die() { echo "m09-collect-teardown-logs: $*" >&2; exit 2; }

# Every object in the namespace with a finalizer, one "Kind<TAB>name<TAB>finalizers" line each.
finalized_objects() { # ns types
  [[ -n "$2" ]] || return 0
  { k get "$2" -n "$1" --ignore-not-found -o json 2>/dev/null || echo '{"items":[]}'; } \
    | jq -r '.items[] | select((.metadata.finalizers // []) | length > 0)
             | [.kind, .metadata.name, (.metadata.finalizers | join(","))] | @tsv'
}

start() { # ns workdir
  local ns="$1" dir="$2" types pod
  k get namespace "${ns}" >/dev/null || die "namespace ${ns} not found"
  mkdir -p "${dir}/logs"
  now >"${dir}/start-time"
  types="$(k api-resources --namespaced=true --verbs=list -o name | paste -sd, -)"
  finalized_objects "${ns}" "${types}" | sort >"${dir}/objects.tsv"
  cut -f1 "${dir}/objects.tsv" | sort -u | while read -r kind; do
    k api-resources --namespaced=true --verbs=list --no-headers | awk -v k="${kind}" '$NF == k { print $1; exit }'
  done | paste -sd, - >"${dir}/types"
  : >"${dir}/followers"
  for pod in $(k get pods -n "${ns}" -l cnpg.io/cluster -o name); do
    k logs -f -n "${ns}" "${pod}" -c postgres --since=1s >"${dir}/logs/instance-${pod#pod/}.log" 2>/dev/null &
    echo $! >>"${dir}/followers"
  done
  echo "start: $(wc -l <"${dir}/objects.tsv") finalized objects in ${ns}, $(wc -l <"${dir}/followers") log followers"
}

stop_followers() { # workdir
  local pid
  [[ -f "$1/followers" ]] || return 0
  while read -r pid; do kill "${pid}" 2>/dev/null || true; done <"$1/followers"
  while read -r pid; do wait "${pid}" 2>/dev/null || true; done <"$1/followers"
  : >"$1/followers"
}

# Samples the recorded objects every second; prints a line each time an object's finalizers change or it goes.
timeline() { # ns workdir
  local ns="$1" dir="$2" deadline=$((SECONDS + TIMEOUT_S)) cur
  cp "${dir}/objects.tsv" "${dir}/last.tsv"
  while ((SECONDS < deadline)); do
    cur="$(finalized_objects "${ns}" "$(cat "${dir}/types")" | sort)"
    while IFS=$'\t' read -r kind name fins; do
      local now_line
      now_line="$(awk -F'\t' -v k="${kind}" -v n="${name}" '$1 == k && $2 == n { print $3 }' <<<"${cur}")"
      if [[ -z "${now_line}" ]]; then
        echo "$(now) ${kind}/${name} finalizers cleared (object gone)"
      elif [[ "${now_line}" != "${fins}" ]]; then
        echo "$(now) ${kind}/${name} finalizers ${now_line}"
      fi
    done <"${dir}/last.tsv"
    printf '%s\n' "${cur}" | sed '/^$/d' >"${dir}/last.tsv"
    if ! k get namespace "${ns}" >/dev/null 2>&1; then
      echo "$(now) namespace/${ns} gone"
      return 0
    fi
    sleep 1
  done
  echo "$(now) TIMEOUT after ${TIMEOUT_S}s: namespace/${ns} still present"
  return 1
}

# Operator log lines about the namespace since start, reduced to time, level, message, kind/name and error.
operator_logs() { # ns workdir
  local ns="$1" dir="$2" since deploy
  since="$(cat "${dir}/start-time")"
  for deploy in $(k get deploy -n "${NEXUS_NS}" -o name); do
    k logs -n "${NEXUS_NS}" "${deploy}" --since-time="${since}" >"${dir}/logs/${deploy#*/}.log" 2>/dev/null || true
  done
  for deploy in $(k get deploy -n "${CNPG_NS}" -o name); do
    k logs -n "${CNPG_NS}" "${deploy}" --since-time="${since}" >"${dir}/logs/cnpg-${deploy#*/}.log" 2>/dev/null || true
  done
}

# JSON log lines in file $1 that name namespace $2, as "ts level msg kind/name error". We shorten an error over
# 200 characters in the middle, not at the end: the API server puts the reason the verdicts classify on ("because
# it is being terminated") last, and a cut at 200 lost it for a release name as long as realtime-gateway's.
excerpt() { # file ns
  jq -Rr --arg ns "$2" 'fromjson? | select(.namespace == $ns)
      | [.ts, .level, .msg, ((.kind // .controllerKind // "") + "/" + (.name // "")),
         ((.error // .err // "") | tostring | if length > 200 then .[0:120] + " ... " + .[-75:] else . end)]
      | join(" | ")' "$1" 2>/dev/null || true
}

# The object's lines, in log order, from the excerpt files in $1. A Helm CR's lines come from the one operator
# file that logs its kind; controller-runtime's "Reconciler error" lines name the object without its kind, so in
# that file we also take "/<name>". A Database's lines come from the CNPG instance managers and the CNPG operator.
object_lines() { # excerpts-dir kind name fins
  local d="$1" kind="$2" name="$3" fins="$4" f
  case ",${fins}," in
    *",${HELM_FINALIZER},"*)
      for f in "${d}"/nexus-*.txt; do
        [[ -f "${f}" ]] && grep -qF " | ${kind}/" "${f}" || continue
        awk -F' [|] ' -v o="${kind}/${name}" -v b="/${name}" '$4 == o || $4 == b' "${f}"
      done ;;
    *",${CNPG_FINALIZER},"*)
      cat "${d}"/instance-*.txt "${d}"/cnpg-*.txt 2>/dev/null \
        | awk -F' [|] ' -v n="${name}" '$4 ~ ("/" n "$")' | sort -s -t'|' -k1,1 ;;
  esac
}

# "terminating other after clears" for one object's lines; $1 is the time the sampler saw it gone.
classify() { # gone-ts < lines
  awk -F' [|] ' -v gone="$1" '
    { ts = substr($1, 1, 19) }
    $3 ~ /^(Uninstalled release|Release not found|Removing finalizer)$/ { clears++ }
    $3 == "Removing finalizer" { removed = NR }
    $2 == "error" {
      if ($5 ~ /because it is being terminated/) { term++; seen = 1 }
      else if (seen && $5 ~ /the object has been modified/) { term++ }
      else { other++ }
      n++; enr[n] = NR; ets[n] = ts
    }
    END {
      for (i = 1; i <= n; i++) {
        if (removed) { if (enr[i] > removed) after++ }
        else if (gone != "" && ets[i] > substr(gone, 1, 19)) { after++ }
      }
      printf "%d %d %d %d\n", term, other, after, clears
    }'
}

# One PASS, FAIL or INFO line per recorded object. Reads objects.tsv, cleared.tsv (kind, name, time) and
# excerpts/*.txt in $1. Returns 1 on any FAIL.
verdicts() { # dir
  local dir="$1" fail=0 kind name fins gone term other after clears counts
  while IFS=$'\t' read -r kind name fins; do
    case ",${fins}," in
      *",${HELM_FINALIZER},"* | *",${CNPG_FINALIZER},"*) ;;
      *) echo "INFO ${kind}/${name} (${fins}) is not an app finalizer; timeline only"; continue ;;
    esac
    gone="$(awk -F'\t' -v k="${kind}" -v n="${name}" '$1 == k && $2 == n { print $3; exit }' "${dir}/cleared.tsv")"
    read -r term other after clears < <(object_lines "${dir}/excerpts" "${kind}" "${name}" "${fins}" | classify "${gone}")
    counts="${term} terminating (max ${MAX_TERMINATING}), ${other} other (max ${MAX_ERRORS}), ${after} after clear, ${clears} uninstall/clear lines"
    if [[ -z "${gone}" ]]; then
      echo "FAIL [AC 13] ${kind}/${name}: finalizer ${fins} not cleared; ${counts}"; fail=1
    elif ((after > 0)); then
      echo "FAIL [AC 13] ${kind}/${name}: errors after its finalizer cleared (retry loop); ${counts}"; fail=1
    elif ((other > MAX_ERRORS)); then
      echo "FAIL [AC 13] ${kind}/${name}: too many other errors; ${counts}"; fail=1
    elif ((term > MAX_TERMINATING)); then
      echo "FAIL [AC 13] ${kind}/${name}: too many terminating-namespace errors; ${counts}"; fail=1
    else
      echo "PASS [AC 13] ${kind}/${name}: ${fins} cleared at ${gone}; ${counts}"
    fi
  done <"${dir}/objects.tsv"
  # Errors about objects without a finalizer (a CNPG Cluster, say) gate nothing, but we show their volume.
  cat "${dir}"/excerpts/*.txt 2>/dev/null | awk -F' [|] ' '
    $2 == "error" && $4 !~ /^\// {
      c = ($5 ~ /because it is being terminated/) ? "terminating" : "other"; n[$4 " " c]++ }
    END { for (k in n) print k, n[k] }' | sort | while read -r obj cls count; do
      grep -q "^${obj%%/*}"$'\t'"${obj#*/}"$'\t' "${dir}/objects.tsv" ||
        echo "INFO ${obj}: no finalizer; ${count} ${cls} error lines (not gated)"
    done
  return "${fail}"
}

finish() { # ns workdir evidence
  local ns="$1" dir="$2" ev="$3" fail=0 tl_rc=0 f logs
  [[ -f "${dir}/objects.tsv" ]] || die "run start first (${dir}/objects.tsv missing)"
  {
    echo "== AC 13: teardown of ${ns}, from $(cat "${dir}/start-time")"
    echo "-- objects with finalizers at start (kind, name, finalizers)"
    cat "${dir}/objects.tsv"
    echo "-- timeline (1 s samples)"
  } >>"${ev}"
  timeline "${ns}" "${dir}" | tee "${dir}/timeline.txt" >>"${ev}" || tl_rc=1
  timeline_cleared <"${dir}/timeline.txt" >"${dir}/cleared.tsv"
  stop_followers "${dir}"
  operator_logs "${ns}" "${dir}"
  mkdir -p "${dir}/excerpts"
  echo "-- operator log excerpts for ${ns} (ts | level | msg | kind/name | error)" >>"${ev}"
  for f in "${dir}"/logs/*.log; do
    logs="$(excerpt "${f}" "${ns}")"
    [[ -n "${logs}" ]] || continue
    printf '%s\n' "${logs}" >"${dir}/excerpts/$(basename "${f}" .log).txt"
    echo "# $(basename "${f}" .log): $(wc -l <<<"${logs}") lines" >>"${ev}"
    printf '%s\n' "${logs}" >>"${ev}"
  done
  echo "-- verdicts" >>"${ev}"
  verdicts "${dir}" >>"${ev}" || fail=1
  if ((tl_rc != 0)); then
    echo "FAIL [AC 13] ${ns} not gone within ${TIMEOUT_S}s" >>"${ev}"; fail=1
  fi
  return "${fail}"
}

# kind, name and time for every "finalizers cleared" line of a timeline.
timeline_cleared() {
  awk '$3 == "finalizers" && $4 == "cleared" { split($2, a, "/"); print a[1] "\t" a[2] "\t" $1 }'
}

# Rebuilds objects, timeline and excerpts from the last teardown section of an evidence file, then reruns verdicts.
reclassify() { # evidence
  local ev="$1" dir
  [[ -f "${ev}" ]] || die "no evidence file ${ev}"
  dir="$(mktemp -d)"
  awk -v d="${dir}" '
    /^== AC 13: teardown of / { sec++; part = ""; name = "" }
    { if (sec == 0) next }
    /^-- objects with finalizers/ { part = "obj"; next }
    /^-- timeline/ { part = "tl"; next }
    /^-- operator log excerpts/ { part = "ex"; next }
    /^-- verdicts/ { part = ""; next }
    part == "ex" && /^# [^ ]+: [0-9]+ lines$/ { name = substr($2, 1, length($2) - 1); next }
    part == "obj" { print > (d "/obj." sec) }
    part == "tl"  { print > (d "/tl." sec) }
    part == "ex" && name != "" { print > (d "/ex." sec "." name) }
    END { print sec > (d "/last") }
  ' "${ev}"
  local last; last="$(cat "${dir}/last")"
  ((last > 0)) || { rm -rf "${dir}"; die "no '== AC 13: teardown of' section in ${ev}"; }
  mkdir -p "${dir}/run/excerpts"
  cp "${dir}/obj.${last}" "${dir}/run/objects.tsv"
  timeline_cleared <"${dir}/tl.${last}" >"${dir}/run/cleared.tsv"
  for f in "${dir}"/ex."${last}".*; do
    [[ -f "${f}" ]] && cp "${f}" "${dir}/run/excerpts/${f##*/ex."${last}".}.txt"
  done
  local rc=0
  verdicts "${dir}/run" || rc=1
  rm -rf "${dir}"
  return "${rc}"
}

trap 'stop_followers "${WORKDIR:-/nonexistent}" 2>/dev/null || true' EXIT
case "${1:-}" in
  start)  [[ $# -eq 3 ]] || die "usage: $0 start <namespace> <workdir>"
          WORKDIR="$3"; trap - EXIT; start "$2" "$3" ;;
  finish) [[ $# -eq 4 ]] || die "usage: $0 finish <namespace> <workdir> <evidence-file>"
          WORKDIR="$3"; finish "$2" "$3" "$4" ;;
  stop)   [[ $# -eq 2 ]] || die "usage: $0 stop <workdir>"
          WORKDIR="$2"; stop_followers "$2" ;;
  reclassify) [[ $# -eq 2 ]] || die "usage: $0 reclassify <evidence-file>"
          reclassify "$2" ;;
  excerpt) [[ $# -eq 3 ]] || die "usage: $0 excerpt <json-log> <namespace>"
          excerpt "$2" "$3" ;;
  *) die "usage: $0 start <namespace> <workdir> | finish <namespace> <workdir> <evidence-file> | stop <workdir> | reclassify <evidence-file> | excerpt <json-log> <namespace>" ;;
esac
