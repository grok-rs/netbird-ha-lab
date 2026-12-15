#!/usr/bin/env python3
"""Break parts of the lab and measure how long clients are cut off.
"blocked" is the longest gap between two successful calls, so about 0.3s means no outage."""
import json, os, re, subprocess, sys, time

P = "nb-ha-lab"
CLIENTS = ["direct", "relayed"]
def sh(*a, check=True):
    r = subprocess.run(a, capture_output=True, text=True)
    if check and r.returncode: raise RuntimeError(f"{' '.join(a)}: {r.stderr.strip()[-300:]}")
    return r.stdout + r.stderr
def cn(*names): return [f"{P}-{n}-1" for n in names]
def docker(verb, *names): sh("docker", *verb.split(), *cn(*names))

def cut(*names): sh("./lab.sh", "break", *names)
def heal(): sh("./lab.sh", "heal")

def samples(client, since):
    out = sh("docker", "logs", "--since", f"{since - 3:.0f}", *cn(f"probe-{client}"))
    rows = [json.loads(l) for l in out.splitlines() if l.startswith("{")]
    return [r for r in rows if r["t"] >= since - 2]
ok = lambda r: r["via"].startswith("router-")

def home_relay(client):
    m = re.search(r"\[(rel://relay-\d)", sh("docker", "exec", *cn(f"client-{client}"), "netbird", "status", "-d", check=False))
    return m[1][6:] if m else "?"

def settle(timeout=240):
    """Wait until everything is healthy and both clients use router-1 for 6 s straight."""
    end = time.time() + timeout
    while time.time() < end:
        now = time.time(); good = True
        for c in CLIENTS:
            rows = [r for r in samples(c, now - 4) if r["kind"] in ("ip", "name")]
            good &= len(rows) > 15 and all(r["via"] == "router-1" for r in rows)
            st = sh("docker", "exec", *cn(f"client-{c}"), "netbird", "status", check=False)
            good &= "Peers count: 3/3" in st
        if good: return
        time.sleep(2)
    raise RuntimeError("lab did not return to a healthy state; check ./lab.sh status")

def report(title, t0, t1, clients=CLIENTS):
    res = {"phase": title}
    for c in clients:
        rows = samples(c, t0)
        for kind in ("ip", "name"):
            good = [r for r in rows if r["kind"] == kind and ok(r) and r["t"] <= t1]
            after = [r for r in good if r["t"] >= t0]
            ts = [r["t"] for r in good] + [t1]
            gap = max((b - a for a, b in zip(ts, ts[1:])), default=t1 - t0)
            via = after[-1]["via"] if after and t1 - after[-1]["t"] < 3 else "BLOCKED"
            res[f"{c}/{kind}"] = {"blocked_s": round(gap, 1), "ends_on": via}
        ses = [r for r in rows if r["kind"] == "session" and t0 <= r["t"] <= t1]
        drops = sum(r["via"].startswith("DROPPED") for r in ses)
        hung = not ses or t1 - ses[-1]["t"] > 3
        res[f"{c}/session"] = "hung" if hung else f"dropped x{drops}" if drops else "kept"
    cells = " | ".join(f"{k}: {v['blocked_s']:>5}s -> {v['ends_on']}" if isinstance(v, dict) else f"{k}: {v}" for k, v in res.items() if k != "phase")
    print(f"  {title:<42} {cells}", flush=True)
    return res

def phase(title, action, watch, clients=CLIENTS):
    """Watch for at least 20 s, then stop once access has been stable for 8 s; `watch` is the limit."""
    t0 = time.time(); action()
    while (el := time.time() - t0) < watch:
        time.sleep(1)
        if el > 20 and all(len(rows := [r for r in samples(c, time.time() - 6) if r["kind"] in ("ip", "name")]) > 40
                           and all(ok(r) for r in rows) for c in clients): break
    return report(title, t0, time.time(), clients)

def s_stop():   # planned maintenance
    return [phase("router-1 stopped cleanly", lambda: docker("stop", "router-1"), 45),
            phase("router-1 back", lambda: docker("start", "router-1"), 45)]
def s_crash():  # process/VM gone
    return [phase("router-1 killed", lambda: docker("kill -s KILL", "router-1"), 100),
            phase("router-1 back", lambda: docker("start", "router-1"), 45)]
def s_power():  # power loss: nothing is closed, it just goes silent
    return [phase("router-1 loses power", lambda: cut("router-1"), 180),
            phase("router-1 back", heal, 60)]
def s_double():
    return [phase("router-1 and router-2 lose power", lambda: cut("router-1", "router-2"), 200),
            phase("both back", heal, 60)]
def s_lan():    # VPN side healthy, but the router lost the private network
    def cut_lan(): sh("docker", "network", "disconnect", f"{P}_office", *cn("router-1"))
    def heal_lan():
        sh("docker", "network", "connect", "--ip", "10.201.2.31", f"{P}_office", *cn("router-1")); docker("restart", "router-1")
    return [phase("router-1 lost the office LAN only", cut_lan, 60), phase("LAN restored", heal_lan, 45)]
def s_relay():
    r = home_relay("relayed"); print(f"  (client-relayed uses {r})")
    return [phase(f"{r} loses power", lambda: cut(r), 120), phase(f"{r} back", heal, 45)]
def s_mgmt():
    return [phase("management loses power, routers fine", lambda: cut("mgmt-1"), 60),
            phase("...then router-1 too", lambda: cut("router-1"), 180),
            phase("all back", heal, 60)]
def s_server1():
    print(f"  (home relays: direct={home_relay('direct')} relayed={home_relay('relayed')})")
    out = [phase("SERVER 1 DIES (mgmt+relay+router)", lambda: cut("server1"), 200)]
    def reboot(): docker("restart -t 2", "client-direct"); docker("restart -t 1", "probe-direct")
    out.append(phase("...user restarts client, no standby", reboot, 40, ["direct"]))
    out.append(phase("...standby mgmt-2 started", lambda: sh("docker", "compose", "--profile", "standby", "up", "-d", "--no-deps", "mgmt-2"), 90))
    out.append(phase("server 1 back, standby off", heal, 90))
    return out

S = {k[2:]: v for k, v in list(globals().items()) if k.startswith("s_")}
def main():
    args = sys.argv[1:]; n = 1
    if args and args[0].startswith("-n"): n = int(args.pop(0)[2:])
    names = args or list(S)
    if bad := [a for a in names if a not in S]: sys.exit(f"unknown {bad}; choose from {', '.join(S)}")
    os.makedirs("results", exist_ok=True); allres = []
    for name in names:
        for i in range(n):
            print(f"== {name} (run {i + 1}/{n})", flush=True); settle()
            allres.append({"scenario": name, "run": i + 1, "phases": S[name]()})
            json.dump(allres, open("results/last.json", "w"), indent=1)
    settle(); print("lab healthy again")
main()
