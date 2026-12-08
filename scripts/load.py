import json, sys, time, threading, urllib.request, urllib.error
# Constant-rate load: one request every 1/rps seconds for `seconds`, each in its own thread.
# Usage: load.py <url> <out.json> <rps> <seconds>
url, out, rps, seconds = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4])
body = json.dumps({"model": "facebook/opt-125m", "prompt": "hi", "max_tokens": 4}).encode()
codes, lock = {}, threading.Lock()
def one():
    try:
        code = urllib.request.urlopen(urllib.request.Request(url, body, {"content-type": "application/json"}), timeout=200).status
    except urllib.error.HTTPError as e:
        code = e.code
    except Exception:
        code = -1
    with lock: codes[str(code)] = codes.get(str(code), 0) + 1
t0, th, i = time.time(), [], 0
while time.time() - t0 < seconds:
    t = threading.Thread(target=one); t.start(); th.append(t); i += 1
    time.sleep(max(0.0, t0 + i / rps - time.time()))
sent_end = time.time()
for t in th: t.join()
summary = {"start_utc": time.strftime("%H:%M:%S", time.gmtime(t0)), "send_end_utc": time.strftime("%H:%M:%S", time.gmtime(sent_end)),
           "sent": i, "rps": rps, "codes": codes}
json.dump(summary, open(out, "w"), indent=1)
print(json.dumps(summary))
