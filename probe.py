"""Runs inside a client's network. Calls the target 4x a second and logs which router the
target saw, one JSON line per call:
  ip, name  a fresh connection each time, by IP and by DNS name
  session   one long-lived TCP connection, like SSH or a database; logs DROPPED when it dies"""
import http.client, json, re, sys, threading, time

TARGETS = {"ip": "10.201.2.10", "name": "app.office.lab"}
ROUTERS = {"10.201.2.31": "router-1", "10.201.2.32": "router-2", "10.201.2.33": "router-3"}

def log(row):
    sys.stdout.write(json.dumps(row) + "\n")  # one write, so threads cannot interleave
    sys.stdout.flush()

def call(host):
    c = http.client.HTTPConnection(host, 80, timeout=1)
    try:
        c.request("GET", "/")
        src = re.search(r"RemoteAddr: ([\d.]+)", c.getresponse().read().decode())
        return ROUTERS.get(src[1], src[1]) if src else "no-addr"
    except Exception as e:
        return "FAIL:" + type(e).__name__
    finally:
        c.close()

def loop(kind, host):
    while True:
        t = time.time()
        log({"t": round(t, 2), "kind": kind, "via": call(host)})
        time.sleep(max(0, 0.25 - (time.time() - t)))

def session():
    c = None
    while True:
        t = time.time()
        try:
            if c is None:
                c = http.client.HTTPConnection(TARGETS["ip"], 80, timeout=60)
                c.connect()
            c.request("GET", "/")
            via = ROUTERS.get(re.search(r"RemoteAddr: ([\d.]+)", c.getresponse().read().decode())[1])
        except Exception as e:
            via, c = "DROPPED:" + type(e).__name__, None
        log({"t": round(t, 2), "kind": "session", "via": via})
        time.sleep(0.25)

threading.Thread(target=session, daemon=True).start()
for kind, host in TARGETS.items():
    threading.Thread(target=loop, args=(kind, host), daemon=True).start()
threading.Event().wait()
