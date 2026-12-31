#!/usr/bin/env python3
"""Launch and quit the packaged app under missing conditions, with temporary data. Nothing real is disconnected:
a sandbox profile hides the network, Ollama or external drives from this one process. Usage: conditions.py"""
import json, os, pathlib, re, shutil, sqlite3, subprocess, tempfile, time
root = pathlib.Path(__file__).resolve().parent.parent
tmp = pathlib.Path(tempfile.mkdtemp(prefix="ws-conditions-")).resolve()
# The copy lives on the startup disk, so hiding /Volumes does not hide the app itself.
app = tmp / "Workstation.app"; subprocess.run(["ditto", str(root / "dist/Workstation.app"), str(app)], check=True)
exe = app / "Contents/MacOS/Workstation"
quitter = tmp / "quit"; (tmp / "quit.swift").write_text("import AppKit\nif let a = NSRunningApplication(processIdentifier: pid_t(CommandLine.arguments[1])!) { print(a.terminate()) } else { print(\"gone\") }")
subprocess.run(["swiftc", str(tmp / "quit.swift"), "-o", str(quitter)], check=True)
rule = lambda *r: "(version 1)(allow default)" + "".join(r)
cases = {
    "nothing missing": None,
    "no network": rule("(deny network*)"),
    "no Ollama": rule('(deny network* (remote ip "localhost:11434"))'),
    "no external drive": rule('(deny file* (subpath "/Volumes"))'),
    "all of them": rule("(deny network*)", '(deny file* (subpath "/Volumes"))'),
}
def seed(data):
    p = launch(None, data); time.sleep(1.5); p.terminate(); p.wait(); (data / "launch").unlink(missing_ok=True)
    db = sqlite3.connect(data / "Workstation.sqlite"); db.execute("INSERT INTO kv VALUES('welcome.done','[true]') ON CONFLICT(key) DO UPDATE SET value=excluded.value"); db.commit(); db.close()
def launch(profile, data):
    env = dict(os.environ, WORKSTATION_DATA_DIR=str(data), WORKSTATION_TIMING=str(data / "launch"))
    return subprocess.Popen((["sandbox-exec", "-p", profile] if profile else []) + [str(exe)], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, cwd="/")
def finish(pid, wait):
    asked = subprocess.run([str(quitter), str(pid)], capture_output=True, text=True).stdout.strip(); end = time.time() + 8
    while time.time() < end and wait() is None: time.sleep(0.05)
    return asked, wait()
results = []
try:
    data = tmp / "data"; data.mkdir(); seed(data)
    for name, profile in cases.items():
        (data / "launch").unlink(missing_ok=True); p = launch(profile, data); t = time.time()
        while not (data / "launch").exists() and p.poll() is None and time.time() - t < 20: time.sleep(0.02)
        ready = (data / "launch").exists(); time.sleep(5); alive = p.poll() is None
        asked, code = finish(p.pid, p.poll) if alive else ("", p.returncode)
        results.append({"case": name, "ready": ready, "running_after_5s": alive, "quit_exit": code})
        if code is None: p.kill()
    # Opened by launchd, the app has its own identity and has never been granted a permission.
    (data / "launch").unlink(missing_ok=True); subprocess.run(["open", "-n", "-g", "--env", f"WORKSTATION_DATA_DIR={data}", "--env", f"WORKSTATION_TIMING={data / 'launch'}", str(app)], check=True)
    t = time.time()
    while not (data / "launch").exists() and time.time() - t < 20: time.sleep(0.02)
    time.sleep(5); pid = subprocess.run(["pgrep", "-f", str(exe)], capture_output=True, text=True).stdout.split()
    gone = lambda: 0 if pid and subprocess.run(["kill", "-0", pid[0]], capture_output=True).returncode else None
    asked, code = finish(int(pid[0]), gone) if pid else ("", None)
    results.append({"case": "no permissions", "ready": (data / "launch").exists(), "running_after_5s": bool(pid), "quit_exit": code})
finally: shutil.rmtree(tmp, ignore_errors=True)
print("\n".join(json.dumps(r) for r in results))
