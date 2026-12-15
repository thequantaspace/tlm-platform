#!/usr/bin/env bash
# Runs the platform Collector's transform/strip-url-query processor, exactly as written in
# deploy/platform/observability/opentelemetry-collector-values.yaml, in a local Collector container,
# sends it one span whose URL attributes carry a query, and checks what comes out. No cluster needed.
# It uses the Collector image already on this machine and never pulls one.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="${COLLECTOR_IMAGE:-otel/opentelemetry-collector-k8s:0.166.0}"
VALUES="${ROOT}/deploy/platform/observability/opentelemetry-collector-values.yaml"
PROCESSOR=transform/strip-url-query

docker image inspect "${IMAGE}" >/dev/null 2>&1 || { echo "FAIL ${IMAGE} is not on this machine (we never pull it here)" >&2; exit 1; }
TMP="$(mktemp -d)"
CID=""
cleanup() { [[ -n "${CID}" ]] && docker rm -f "${CID}" >/dev/null 2>&1; rm -rf "${TMP}"; }
trap cleanup EXIT
chmod 0777 "${TMP}"

# The test config: an OTLP/HTTP receiver, our processor taken from the values file, a file exporter.
python3 - "${VALUES}" "${PROCESSOR}" >"${TMP}/config.yaml" <<'PY'
import json, sys, yaml
values, name = sys.argv[1:]
cfg = yaml.safe_load(open(values))["config"]
if name not in cfg["service"]["pipelines"]["traces"]["processors"]:
    sys.exit(f"{name} is not in the traces pipeline")
print(json.dumps({
    "receivers": {"otlp": {"protocols": {"http": {"endpoint": "0.0.0.0:4318"}}}},
    "processors": {name: cfg["processors"][name]},
    "exporters": {"file": {"path": "/out/spans.json"}},
    "service": {"pipelines": {"traces": {"receivers": ["otlp"], "processors": [name], "exporters": ["file"]}}},
}))
PY

CID="$(docker run -d --user 10001 -p 127.0.0.1::4318 -v "${TMP}:/out" -v "${TMP}/config.yaml:/etc/otel.yaml:ro" \
  "${IMAGE}" --config /etc/otel.yaml)"
PORT="$(docker port "${CID}" 4318/tcp | head -1 | sed 's/.*://')"

MARK="m$(openssl rand -hex 6)"
url_attr() { printf '{"key":"%s","value":{"stringValue":"%s"}}' "$1" "$2"; }
attrs="$(url_attr http.url "https://t1.example.com/setup?token=${MARK}"),$(url_attr url.full "https://t1.example.com/setup?token=${MARK}#f"),$(url_attr url.original "https://t1.example.com/setup?token=${MARK}"),$(url_attr http.target "/setup?token=${MARK}"),$(url_attr url.query "token=${MARK}"),$(url_attr url.path /setup)"
body="{\"resourceSpans\":[{\"resource\":{},\"scopeSpans\":[{\"spans\":[{\"traceId\":\"$(openssl rand -hex 16)\",\"spanId\":\"$(openssl rand -hex 8)\",\"name\":\"GET /setup\",\"kind\":2,\"startTimeUnixNano\":\"1\",\"endTimeUnixNano\":\"2\",\"attributes\":[${attrs}]}]}]}]}"
code=""
for _ in $(seq 40); do
  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "${body}" "http://127.0.0.1:${PORT}/v1/traces" || true)"
  [[ "${code}" == 200 ]] && break
  sleep 0.25
done
[[ "${code}" == 200 ]] || { echo "FAIL the Collector did not accept the span (HTTP ${code})" >&2; docker logs "${CID}" 2>&1 | tail -5 >&2; exit 1; }
for _ in $(seq 40); do [[ -s "${TMP}/spans.json" ]] && break; sleep 0.25; done

python3 - "${TMP}/spans.json" "${MARK}" <<'PY'
import json, sys
path, mark = sys.argv[1:]
raw = open(path).read()
attrs = {}
for line in raw.splitlines():
    for rs in json.loads(line)["resourceSpans"]:
        for ss in rs["scopeSpans"]:
            for sp in ss["spans"]:
                attrs.update({a["key"]: a["value"].get("stringValue") for a in sp["attributes"]})
want = {"http.url": "https://t1.example.com/setup", "url.full": "https://t1.example.com/setup",
        "url.original": "https://t1.example.com/setup", "http.target": "/setup", "url.path": "/setup"}
fail = [f"{k} = {attrs.get(k)!r}, want {v!r}" for k, v in want.items() if attrs.get(k) != v]
if "url.query" in attrs:
    fail.append("url.query is still present")
if mark in raw:
    fail.append(f"the mark appears {raw.count(mark)} times in the exported spans")
for f in fail:
    print("FAIL", f, file=sys.stderr)
if fail:
    sys.exit(1)
print("PASS collector strips the query from http.url, url.full, url.original and http.target, drops url.query")
PY
