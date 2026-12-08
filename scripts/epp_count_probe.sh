#!/bin/bash
# How many times does one client request pass through the EPP, compared with the model server?
# Sends N requests one by one and prints, per request: EPP request_total delta (read from the EPP pod),
# model server request_success_total delta, and how many "EPP received request" log lines the EPP wrote meanwhile.
# Usage: epp_count_probe.sh <namespace> <llmisvc-name> [n] [gateway_local_port]
set -u
K="kubectl --context ${KUBE_CONTEXT:-kind-llmisvc}"
NS=$1; NAME=$2; N=${3:-3}; GW=${4:-28598}
epp=$($K -n "$NS" get pod -o name | grep "$NAME-kserve-router-scheduler" | head -1)
gw=$($K -n envoy-gateway-system get svc -o name | grep kserve-ingress | head -1)
$K -n envoy-gateway-system port-forward "$gw" "$GW:80" >/dev/null 2>&1 & pf_gw=$!
$K -n "$NS" port-forward "$epp" 29290:9090 >/dev/null 2>&1 & pf_epp=$!
# A forward left over from an earlier run would keep 29290 pointed at another tenant's EPP.
trap 'kill $pf_gw $pf_epp 2>/dev/null' EXIT
sleep 4
epp_total() { curl -s http://127.0.0.1:29290/metrics | awk '/^llm_d_epp_request_total/ {s+=$NF} END {print s+0}'; }
sim_total() {  # sum over all model server pods; reads each pod's /metrics through the API server proxy
  local s=0 p v
  for p in $($K -n "$NS" get pod -l app.kubernetes.io/component=llminferenceservice-workload -o jsonpath='{.items[*].metadata.name}'); do
    v=$($K get --raw "/api/v1/namespaces/$NS/pods/$p:8000/proxy/metrics" 2>/dev/null | awk '/^vllm:request_success_total/ {s+=$NF} END {print s+0}')
    s=$((s + ${v%.*}))
  done
  echo $s
}
echo "# $NS/$NAME epp=$epp $(date -u +%FT%TZ)"
for i in $(seq 1 "$N"); do
  e0=$(epp_total); s0=$(sim_total); t0=$(python -c "import time;print(time.time())")
  code=$(curl -s -o /dev/null -w "%{http_code}" -m 150 -H 'content-type: application/json' \
    -d '{"model":"facebook/opt-125m","prompt":"hi","max_tokens":4}' "http://127.0.0.1:$GW/$NS/$NAME/v1/completions")
  sleep 1
  e1=$(epp_total); s1=$(sim_total)
  logs=$($K -n "$NS" logs "$epp" --since=1m 2>/dev/null | python -c "
import sys,json
t0=float(sys.argv[1]); n=0
for l in sys.stdin:
    try: d=json.loads(l)
    except ValueError: continue
    if d.get('msg')=='EPP received request' and d.get('ts',0)>=t0: n+=1
print(n)" "$t0")
  sleep 2
  echo "req=$i code=$code epp_request_total_delta=$((${e1%.*} - ${e0%.*})) model_server_success_delta=$((s1 - s0)) epp_received_log_lines=$logs"
done
