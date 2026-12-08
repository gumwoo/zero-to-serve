import json, sys, time, threading, urllib.request, urllib.error
# Send N requests at once (one thread each), each with a prompt of PROMPT_BYTES bytes, and wait for all of them.
# Used while the pool is at 0 and nothing can wake it, so every request stays in the EPP flow-control queue.
# Usage: hold_burst.py <url> <out.json> <n> <prompt_bytes>
url, out, n, size = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
body = json.dumps({"model": "facebook/opt-125m", "prompt": "a" * size, "max_tokens": 4}).encode()
codes, lat, lock = {}, [], threading.Lock()
t0 = time.time()
def one():
    s = time.time()
    try:
        code = urllib.request.urlopen(urllib.request.Request(url, body, {"content-type": "application/json"}), timeout=300).status
    except urllib.error.HTTPError as e:
        code = e.code
    except Exception as e:
        code = type(e).__name__
    with lock:
        codes[str(code)] = codes.get(str(code), 0) + 1; lat.append(time.time() - s)
th = [threading.Thread(target=one) for _ in range(n)]
for t in th: t.start()
sent = time.time() - t0
for t in th: t.join()
summary = {"start_utc": time.strftime("%H:%M:%S", time.gmtime(t0)), "n": n, "prompt_bytes": size, "body_bytes": len(body),
           "send_seconds": round(sent, 2), "codes": codes, "max_latency": round(max(lat), 2)}
json.dump(summary, open(out, "w"), indent=1)
print(json.dumps(summary))
