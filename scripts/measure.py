#!/usr/bin/env python3
"""Measure the packaged app with a temporary data folder. Usage: measure.py [idle_seconds] [scenario]
Scenarios: idle (menu bar only), monitoring (menu bar readings and background history on), automation (triggers on),
effects (live artwork drawing at full size, with only a sliver of its window on screen), covered (live wallpaper behind other windows), window (overview open), launch (5 starts), palette (30 openings, waits until nobody is typing).
Reads CPU time, physical footprint, wakeups and sockets for the app and any children."""
import json, os, pathlib, sqlite3, statistics, subprocess, sys, tempfile, time, shutil, re
root = pathlib.Path(__file__).resolve().parent.parent
exe = root / "dist/Workstation.app/Contents/MacOS/Workstation"
seconds = float(sys.argv[1]) if len(sys.argv) > 1 else 300
scenario = sys.argv[2] if len(sys.argv) > 2 else "idle"
def tree(pid):
    kids = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
    return [pid] + [p for k in kids for p in tree(int(k))]
def cpu(pids):
    t = 0
    for line in subprocess.run(["ps", "-o", "time=", "-p", ",".join(map(str, pids))], capture_output=True, text=True).stdout.split():
        parts = [float(x) for x in line.replace("-", ":").split(":")]; t += sum(v * 60 ** i for i, v in enumerate(reversed(parts)))
    return t
def footprint(pid):
    o = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
    get = lambda k: next((float(m[1]) * {"KB": 1 / 1024, "MB": 1, "GB": 1024}[m[2]] for m in [re.search(k + r":\s*([\d.]+) (KB|MB|GB)", o)] if m), None)
    return get("phys_footprint"), get("phys_footprint_peak")
def start(data, extra={}):
    env = dict(os.environ, WORKSTATION_DATA_DIR=str(data), WORKSTATION_TIMING=str(data / "launch"), **extra); t = time.time()
    p = subprocess.Popen([str(exe)], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    while not (data / "launch").exists() and time.time() - t < 15: time.sleep(0.005)
    return p, (time.time() - t) * 1000
tmp = pathlib.Path(tempfile.mkdtemp(prefix="ws-measure-")); out = {"scenario": scenario, "seconds": seconds}
out["screen_locked"] = '"IOConsoleLocked" = Yes' in subprocess.run(["ioreg", "-n", "Root", "-d1"], capture_output=True, text=True).stdout
try:
    data = tmp / "a"; data.mkdir()
    p, _ = start(data); time.sleep(2); p.terminate(); p.wait()
    db = sqlite3.connect(data / "Workstation.sqlite")
    on = {"monitoring": {"menu.stats": True, "monitor.continuous": True}, "automation": {"automation.triggers": True}, "effects": {"desktop.live": True, "desktop.battery": True}, "covered": {"desktop.live": True, "desktop.battery": True}}
    for k, v in ({"welcome.done": True} | on.get(scenario, {})).items():
        db.execute("INSERT INTO kv VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", (k, json.dumps([v])))
    db.commit(); db.close()
    if scenario == "launch":
        times = []
        for _ in range(5):
            (data / "launch").unlink(missing_ok=True); p, ms = start(data, {"WORKSTATION_OPEN": "1"}); times.append(round(ms)); time.sleep(1); p.terminate(); p.wait()
        out["launch_ms"] = times; out["note"] = "Process start to window on screen. Warm disk cache."
    elif scenario == "palette":
        idle = lambda: int(re.search(r'"HIDIdleTime" = (\d+)', subprocess.run(["ioreg", "-c", "IOHIDSystem"], capture_output=True, text=True).stdout)[1]) / 1e9
        end = time.time() + 45
        while idle() < 3 and time.time() < end: time.sleep(0.5)
        out["waited_for_quiet"] = idle() >= 3
        p, _ = start(data, {"WORKSTATION_PALETTE_TIMING": str(data / "palette")}); p.wait(30)
        ms = sorted(float(x) for x in (data / "palette").read_text().split()); out |= {"attempts": len(ms), "median_ms": round(statistics.median(ms), 1), "p95_ms": round(ms[-(-95 * len(ms) // 100) - 1], 1), "max_ms": round(ms[-1], 1)}
    else:
        (data / "launch").unlink(missing_ok=True); p, _ = start(data, {"WORKSTATION_OPEN": "1"} if scenario == "window" else {"WORKSTATION_ART_FRAMES": str(data / "frames")} if scenario == "effects" else {}); time.sleep(8)
        a, t0, sockets, samples = cpu(tree(p.pid)), time.time(), set(), []; frames = lambda: int((data / "frames").read_text()) if (data / "frames").exists() else 0; f0 = frames()
        while time.time() - t0 < seconds:
            time.sleep(min(5, seconds)); samples.append(footprint(p.pid)[0])
            o = subprocess.run(["lsof", "-nP", "-a", "-i", "-p", ",".join(map(str, tree(p.pid)))], capture_output=True, text=True).stdout; sockets |= set(o.splitlines()[1:])
        out |= {"cpu_percent": round(100 * (cpu(tree(p.pid)) - a) / (time.time() - t0), 3), "footprint_mb": round(statistics.median(x for x in samples if x), 1), "peak_mb": footprint(p.pid)[1], "children": len(tree(p.pid)) - 1, "sockets": sorted(sockets)}
        if scenario == "effects": out["frames_per_second"] = round((frames() - f0) / (time.time() - t0), 1)
        p.terminate(); p.wait()
finally: shutil.rmtree(tmp, ignore_errors=True)
print(json.dumps(out))
