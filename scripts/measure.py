import json, subprocess, sys, collections
node = sys.argv[1]; label = sys.argv[2] if len(sys.argv) > 2 else ""
def run(*a): return subprocess.run(["docker","exec",node,"crictl",*a],capture_output=True,text=True,check=True).stdout
ps = {c["id"]: c for c in json.loads(run("ps","-o","json"))["containers"]}
st = json.loads(run("stats","-o","json"))["stats"]
by_ns = collections.Counter(); by_pod = collections.Counter()
for s in st:
    cid = s["attributes"]["id"]; c = ps.get(cid)
    if not c: continue
    ws = int(s.get("memory",{}).get("workingSetBytes",{}).get("value",0))
    ns = c["labels"].get("io.kubernetes.pod.namespace","?"); pod = c["labels"].get("io.kubernetes.pod.name","?")
    by_ns[ns] += ws; by_pod[(ns, pod.rsplit("-",2)[0] if pod.count("-")>=2 and ns not in ("kube-system",) else pod)] += ws
MiB = 1024*1024
print(f"## {label}")
print("namespace\tworkingSet(MiB)")
for ns, v in sorted(by_ns.items(), key=lambda x: -x[1]): print(f"{ns}\t{v/MiB:.0f}")
print(f"PODS_TOTAL\t{sum(by_ns.values())/MiB:.0f}")
if "-v" in sys.argv:
    for (ns,p), v in sorted(by_pod.items(), key=lambda x: -x[1]): print(f"  {ns}/{p}\t{v/MiB:.0f}")
