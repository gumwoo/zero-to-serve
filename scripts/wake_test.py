import json, sys, time, threading, urllib.request, urllib.error
url, out = sys.argv[1], sys.argv[2]
max_send = float(sys.argv[3]) if len(sys.argv) > 3 else 150
body = json.dumps({"model":"facebook/opt-125m","prompt":"hi","max_tokens":4}).encode()
res, lock, got200 = [], threading.Lock(), threading.Event()
t0 = time.time()
def one(i):
    s = time.time()
    try:
        r = urllib.request.urlopen(urllib.request.Request(url, body, {"content-type":"application/json"}), timeout=200)
        code, txt = r.status, r.read(120).decode(errors="replace")
    except urllib.error.HTTPError as e:
        code, txt = e.code, e.read(120).decode(errors="replace")
    except Exception as e:
        code, txt = -1, repr(e)[:120]
    e_ = time.time()
    with lock: res.append({"i":i,"sent":round(s-t0,2),"done":round(e_-t0,2),"lat":round(e_-s,2),"code":code,"body":txt})
    if code == 200: got200.set()
th, i = [], 0
while not got200.is_set() and time.time()-t0 < max_send:
    t = threading.Thread(target=one, args=(i,)); t.start(); th.append(t); i += 1
    got200.wait(1.0)
for t in th: t.join()
res.sort(key=lambda r: r["i"])
ok = [r for r in res if r["code"] == 200]
summary = {"start_utc": time.strftime("%H:%M:%S", time.gmtime(t0)), "sent": len(res),
  "first200_done": min((r["done"] for r in ok), default=None),
  "first_req": res[0] if res else None,
  "codes": {str(c): sum(1 for r in res if r["code"]==c) for c in sorted({r["code"] for r in res})}}
json.dump({"summary": summary, "requests": res}, open(out, "w"), ensure_ascii=False, indent=1)
print(json.dumps(summary, ensure_ascii=False))
