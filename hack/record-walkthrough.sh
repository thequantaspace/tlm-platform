#!/usr/bin/env bash
# Copyright 2026 The TLM Authors
# SPDX-License-Identifier: Apache-2.0
#
# Records hack/walkthrough.sh as docs/walkthrough/tlm-walkthrough.cast (asciinema) and renders
# docs/walkthrough/tlm-walkthrough.gif (agg), then checks both before anyone commits them:
#   hygiene: the cast holds no token, JWT ("eyJ", "Bearer ey"), setup link ("/setup?"), private key, password,
#            home path, user name or host name, no ACME account email (never printed), and not the word "demo";
#            no email outside example.com and its subdomains; no domain but 127.0.0.1.nip.io, the root domain
#            ${TLM_ROOT_DOMAIN} and its subdomains, example.com, github.com/thequantaspace and the TLM and Nexus
#            API groups as kubectl prints them (tlm.quantaspace.com/v1alpha1, tenant.tlm.quantaspace.com/nexus-free)
#   size:    the GIF is at most 5 MB and plays for at most 120 s
#
# Usage: hack/record-walkthrough.sh (or make record-walkthrough). It runs the walkthrough against the cluster, like
# hack/walkthrough.sh, and needs asciinema (3.x) and agg on the PATH (or in ~/.cargo/bin). The walkthrough's own
# environment (KUBE_CONTEXT, NEXUS_DIR, TLM_ROOT_DOMAIN, WALKTHROUGH_PAUSE) passes through.
#
#   hack/record-walkthrough.sh --scan <cast> [report]   only the hygiene scan of an existing cast (no recording);
#                                                the verdicts go to the report (default stdout), and it exits 1 on
#                                                any finding. The e2e self-test runs it on made-up casts.
#
# The ACME email: the scan reads it from TLM_ACME_EMAIL if set, else from spec.acme.email of the cluster's
# ClusterIssuers (kubectl, if it can reach one). It reaches the scan through the environment, never an argument,
# and the report says only "ACME email: N hits"; any email in the listings is shown as <redacted>.
#
# Environment:
#   RECORD_SIZE (110x30)             the terminal, columns x rows
#   RECORD_IDLE_LIMIT (2)            the longest pause, in seconds, the cast's players show (asciinema metadata)
#   RECORD_GIF_IDLE_LIMIT (4)        the longest pause in the GIF, which nobody can pause, so it is longer
#   WALKTHROUGH_PAUSE (3 here)       the walkthrough's pause after each step, so each step stays readable in the GIF
#   RECORD_FONT_SIZE (14)            agg's font size, in pixels
#   TLM_ROOT_DOMAIN (127.0.0.1.nip.io)  the one root domain (besides nip.io and example.com) the cast may name
#   TLM_ACME_EMAIL                   the email the scan must not find (optional; else read from the cluster)
#   RECORD_EVIDENCE_DIR (.verification/m11-real-domain)  where the hygiene and GIF reports go
#                                    (52-cast-hygiene.txt, 53-gif-meta.txt); the directory is gitignored

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}" || exit 2
SIZE="${RECORD_SIZE:-110x30}"
IDLE="${RECORD_IDLE_LIMIT:-2}"
GIF_IDLE="${RECORD_GIF_IDLE_LIMIT:-4}"
export WALKTHROUGH_PAUSE="${WALKTHROUGH_PAUSE:-3}"
FONT_SIZE="${RECORD_FONT_SIZE:-14}"
EVIDENCE_DIR="${RECORD_EVIDENCE_DIR:-${ROOT}/.verification/m11-real-domain}"
OUT=docs/walkthrough
CAST="${OUT}/tlm-walkthrough.cast"
GIF="${OUT}/tlm-walkthrough.gif"
MAX_BYTES=$((5 * 1024 * 1024))
MAX_SECONDS=120
PATH="${PATH}:${HOME}/.cargo/bin"
ROOT_DOMAIN="${TLM_ROOT_DOMAIN:-127.0.0.1.nip.io}"

# acme_email: the ACME account email to look for, on stdout, for the scan only (never for a log). Empty if unknown.
acme_email() {
  if [[ -n "${TLM_ACME_EMAIL:-}" ]]; then printf '%s' "${TLM_ACME_EMAIL}"; return; fi
  command -v kubectl >/dev/null || return 0
  kubectl --context "${KUBE_CONTEXT:-kind-tlm}" --request-timeout=10s get clusterissuer \
    -o jsonpath='{.items[*].spec.acme.email}' 2>/dev/null | tr ' ' '\n' | head -1
}

# scan_cast <cast>: the hygiene verdicts, one line each, then TOTAL PASS or FAIL; exits 1 on any finding. The
# patterns are built from the environment here and never written to the report.
scan_cast() {
  SCAN_ACME_EMAIL="$(acme_email)" python3 -I - "$1" "${HOME}" "$(id -un)" "$(hostname)" "$(hostname -f 2>/dev/null || hostname)" "${ROOT_DOMAIN}" <<'EOF'
import json, os, re, sys
cast, home, user, host, fqdn, root = sys.argv[1:7]
acme = os.environ.get("SCAN_ACME_EMAIL", "").strip()
lines = open(cast, encoding="utf-8").read().splitlines()
header, text = lines[0], []
for line in lines[1:]:
    ev = json.loads(line)
    if ev[1] == "o":
        text.append(ev[2])
text = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07|\r", "", "".join(text))
body = header + "\n" + text
# The ACME email is counted here and removed before any listing below, so no report line can show it.
acme_hits = len(re.findall(re.escape(acme), body, re.I)) if acme else 0
if acme:
    body = re.sub(re.escape(acme), "<redacted>", body, flags=re.I)
checks = [
    ("a banned word", re.compile(r"\bdemo\b", re.I)),
    ("token=", re.compile(r"token=", re.I)),
    ("eyJ (a JWT)", re.compile(r"eyJ")),
    ("Bearer ey (a bearer JWT)", re.compile(r"Bearer\s+ey")),
    ("/setup? (a setup link)", re.compile(r"/setup\?")),
    ("-----BEGIN", re.compile(r"-----BEGIN")),
    ("password", re.compile(r"password", re.I)),
    ("stray error output", re.compile(r"No such file or directory|command not found|/tmp/tmp\.")),
    ("the home directory", re.compile(re.escape(home))),
    ("the user name", re.compile(r"\b%s\b" % re.escape(user))),
    ("the host name", re.compile(r"\b(%s|%s)\b" % (re.escape(host), re.escape(fqdn)))),
]
bad = acme_hits
print("%s ACME email: %d hits" % ("PASS" if acme_hits == 0 else "FAIL", acme_hits))
for name, rx in checks:
    n = len(rx.findall(body))
    bad += n
    print("%s %s: %d" % ("PASS" if n == 0 else "FAIL", name, n))
emails = sorted(set(re.findall(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}", body)))
foreign = [e for e in emails if not re.search(r"@([a-z0-9-]+\.)*example\.com$", e.lower())]
bad += len(foreign)
print("%s emails: %s; outside example.com: %d" % ("PASS" if not foreign else "FAIL", ", ".join(emails) or "none", len(foreign)))
allowed = re.compile(r"^(([a-z0-9-]+\.)*127\.0\.0\.1\.nip\.io|([a-z0-9-]+\.)*%s|example\.com|github\.com/thequantaspace(/.*)?|([a-z]+\.)?(tlm|nexus)\.quantaspace\.com(/.*)?)$" % re.escape(root))
found = set()
# A host name ends in a top-level domain; YAML paths such as tenant.name or plan.pdb do not count (.name is left out).
TLDS = r"com|net|org|io|dev|app|ai|co|cloud|local|internal|test|localhost|me|us|uk|de|eu"
for m in re.finditer(r"(?<![A-Za-z0-9@._-])((?:[A-Za-z0-9-]+\.)+(?:%s))(?![A-Za-z0-9-])(/[A-Za-z0-9._/-]*)?" % TLDS, body, re.I):
    dom, path = m.group(1).lower(), m.group(2) or ""
    if dom.endswith(".example.com"):
        dom = "example.com"
    found.add(dom + path if dom == "github.com" or dom.endswith(("tlm.quantaspace.com", "nexus.quantaspace.com")) else dom)
foreign = sorted(d for d in found if not allowed.match(d))
bad += len(foreign)
print("%s domains: %s; not allowed: %s" % ("PASS" if not foreign else "FAIL", ", ".join(sorted(found)) or "none", ", ".join(foreign) or "none"))
print("TOTAL %s" % ("PASS" if bad == 0 else "FAIL"))
sys.exit(1 if bad else 0)
EOF
}

if [[ "${1:-}" == --scan ]]; then
  abs() { [[ "$1" == /* ]] && printf '%s' "$1" || printf '%s/%s' "${OLDPWD}" "$1"; }   # we cd'ed to ROOT above
  [[ -f "$(abs "${2:-}")" && -n "${2:-}" ]] || { echo "usage: hack/record-walkthrough.sh --scan <cast> [report]" >&2; exit 2; }
  if [[ -n "${3:-}" ]]; then scan_cast "$(abs "$2")" >"$(abs "$3")"; else scan_cast "$(abs "$2")"; fi
  exit
fi

for tool in asciinema agg python3 kubectl jq curl; do
  command -v "${tool}" >/dev/null || { echo "record-walkthrough: missing tool: ${tool}" >&2; exit 2; }
done
mkdir -p "${OUT}" "${EVIDENCE_DIR}"

header() { # <file> <title> <commands...>: the evidence header
  {
    echo "# $2"
    echo "# $(date -u +%FT%TZ) tlm-platform=$(git -C "${ROOT}" rev-parse --short HEAD 2>/dev/null)$(git -C "${ROOT}" diff --quiet 2>/dev/null || echo +dirty)" \
      "nexus=$(git -C "${NEXUS_DIR:-${ROOT}/../nexus}" rev-parse --short HEAD 2>/dev/null)"
    shift 2
    printf '$ %s\n' "$@"
  } >"$1"
}

# 1. The recording. --headless: no terminal needed, so it runs from make or CI; --return: walkthrough.sh's exit code.
cols="${SIZE%x*}" rows="${SIZE#*x}"
echo "==> recording hack/walkthrough.sh into ${CAST} (${SIZE}, idle limit ${IDLE}s)" >&2
asciinema rec --headless --overwrite --return --quiet --window-size "${SIZE}" --idle-time-limit "${IDLE}" \
  --capture-env TERM --title "TLM walkthrough" --command hack/walkthrough.sh "${CAST}" </dev/null
rc=$?
[[ "${rc}" -eq 0 ]] || { echo "record-walkthrough: hack/walkthrough.sh exited ${rc}; see ${CAST}" >&2; exit 1; }

# 2. The GIF.
echo "==> rendering ${GIF}" >&2
agg --quiet --idle-time-limit "${GIF_IDLE}" --last-frame-duration 4 --cols "${cols}" --rows "${rows}" --font-size "${FONT_SIZE}" \
  --theme asciinema "${CAST}" "${GIF}" || { echo "record-walkthrough: agg failed" >&2; exit 1; }

# 3. Hygiene of the cast: every output event and the header, terminal escapes stripped.
HYG="${EVIDENCE_DIR}/52-cast-hygiene.txt"
header "${HYG}" "Hygiene of ${CAST}: no token, JWT, setup link, key, password, home path, user or host name, foreign email or domain (M11 AC 9)" \
  "hack/record-walkthrough.sh   # the scan below runs on the cast's header and output, ANSI escapes removed"
scan_cast "${CAST}" >>"${HYG}"
hyg=$?

# 4. The GIF's size, frames and playing time (the sum of its frame delays).
META="${EVIDENCE_DIR}/53-gif-meta.txt"
header "${META}" "${GIF}: size, frames and playing time (M11 AC 9: at most 5 MB and 120 s)" \
  "hack/record-walkthrough.sh   # agg --idle-time-limit ${GIF_IDLE} --last-frame-duration 4 --cols ${cols} --rows ${rows} --font-size ${FONT_SIZE} --theme asciinema"
python3 -I - "${GIF}" "${CAST}" "${GIF_IDLE}" "${MAX_BYTES}" "${MAX_SECONDS}" >>"${META}" <<'EOF'
import json, os, sys
gif, cast, idle, max_bytes, max_seconds = sys.argv[1], sys.argv[2], float(sys.argv[3]), int(sys.argv[4]), float(sys.argv[5])
data = open(gif, "rb").read()
assert data[:6] in (b"GIF87a", b"GIF89a"), "not a GIF"
width, height = int.from_bytes(data[6:8], "little"), int.from_bytes(data[8:10], "little")
i, flags = 13, data[10]
if flags & 0x80:
    i += 3 * (2 << (flags & 7))
def skip_blocks(i):
    while data[i]:
        i += data[i] + 1
    return i + 1
frames, delay_cs, pending = 0, 0, 0
while i < len(data):
    b = data[i]
    if b == 0x3B:
        break
    if b == 0x21:
        if data[i + 1] == 0xF9:
            pending = int.from_bytes(data[i + 4:i + 6], "little")
        i = skip_blocks(i + 2)
    elif b == 0x2C:
        lflags = data[i + 9]
        i += 10
        if lflags & 0x80:
            i += 3 * (2 << (lflags & 7))
        i = skip_blocks(i + 1)
        frames += 1
        delay_cs += pending
        pending = 0
    else:
        raise SystemExit("unexpected GIF block 0x%02x at %d" % (b, i))
# The cast's own playing time with the same idle limit (v3 events carry the interval since the previous one).
lines = open(cast, encoding="utf-8").read().splitlines()
hdr = json.loads(lines[0])
played = sum(min(json.loads(l)[0], idle) for l in lines[1:] if l.strip())
size, secs = os.path.getsize(gif), delay_cs / 100
print("gif %s: %d bytes (%.2f MB), %dx%d px, %d frames, plays for %.1f s" % (gif, size, size / 2**20, width, height, frames, secs))
print("cast %s: asciicast v%s, %sx%s, idle limit %s s; with the GIF's idle limit it plays for %.1f s" % (cast, hdr.get("version"), hdr.get("term", {}).get("cols", hdr.get("width")),
      hdr.get("term", {}).get("rows", hdr.get("height")), hdr.get("idle_time_limit"), played))
ok_size, ok_time = size <= max_bytes, secs <= max_seconds
print("%s size %d <= %d bytes" % ("PASS" if ok_size else "FAIL", size, max_bytes))
print("%s playing time %.1f <= %d s" % ("PASS" if ok_time else "FAIL", secs, max_seconds))
sys.exit(0 if ok_size and ok_time else 1)
EOF
meta=$?

cat "${HYG}" "${META}" | grep -E '^(PASS|FAIL|TOTAL|gif|cast) ' >&2
[[ "${hyg}" -eq 0 && "${meta}" -eq 0 ]] || { echo "record-walkthrough: a check failed; do not commit ${CAST} or ${GIF}" >&2; exit 1; }
echo "==> ${CAST} and ${GIF} are ready to commit" >&2
