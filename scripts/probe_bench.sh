#!/bin/bash
# Controlled startupProbe timing: same pod spec as the KServe-generated Deployment, only the startupProbe differs.
# Usage: kubectl apply -f results/2026-12-08-startupprobe-controlled/pt-*.json; scripts/probe_bench.sh
K="kubectl --context kind-llmisvc"
for run in 1 2 3; do for v in pt-s10 pt-s1 pt-nostartup; do
  $K -n tenant-a scale deploy $v --replicas=1 >/dev/null
  $K -n tenant-a rollout status deploy/$v --timeout=120s >/dev/null
  $K -n tenant-a get pod -l app=$v -o json | python -I -c "
import sys,json,datetime as dt
p=json.load(sys.stdin)['items'][0]; f=lambda s: dt.datetime.fromisoformat(s.replace('Z','+00:00'))
c=f(p['metadata']['creationTimestamp']); st=f(p['status']['containerStatuses'][0]['state']['running']['startedAt'])
cond={x['type']:x for x in p['status']['conditions']}; r=f(cond['Ready']['lastTransitionTime'])
print('$v run$run', 'create->start', int((st-c).total_seconds()), 'start->ready', int((r-st).total_seconds()), 'started', p['status']['containerStatuses'][0].get('started'))"
  $K -n tenant-a scale deploy $v --replicas=0 >/dev/null
  $K -n tenant-a wait --for=delete pod -l app=$v --timeout=120s >/dev/null 2>&1
done; done
