#!/usr/bin/env python3
"""ACP checks for the harness features: commands advertised, image
prompts, approval with a diff and an "always" rule that is saved."""
import json, subprocess, sys

oi, cwd = sys.argv[1], sys.argv[2]
p = subprocess.Popen([oi, "rpc"], cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
nid = 0
perms = []

def send(obj):
    p.stdin.write(json.dumps(obj) + "\n"); p.stdin.flush()

def pump_until(pred):
    while True:
        msg = json.loads(p.stdout.readline())
        if msg.get("method") == "session/request_permission":
            perms.append(msg["params"])
            pick = "always" if any(o["optionId"] == "always" for o in msg["params"]["options"]) else "allow"
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"outcome": {"outcome": "selected", "optionId": pick}}})
        if pred(msg):
            return msg

def call(method, params):
    global nid
    nid += 1; my = nid
    send({"jsonrpc": "2.0", "id": my, "method": method, "params": params})
    return pump_until(lambda m: m.get("id") == my and "method" not in m)

def idle(sid):
    return lambda m: m.get("method") == "session/update" and m["params"]["sessionId"] == sid \
        and m["params"]["update"].get("sessionUpdate") == "state_update" and m["params"]["update"]["state"] == "idle"

r = call("initialize", {"protocolVersion": 2, "info": {"name": "t", "version": "0"}, "capabilities": {}})
print("image capability:", "image" in r["result"]["capabilities"]["session"]["prompt"])
print("audio capability:", "audio" in r["result"]["capabilities"]["session"]["prompt"])
r = call("session/new", {"cwd": cwd})
sid = r["result"]["sessionId"]
print("commands:", sorted(c["name"] for c in r["result"]["availableCommands"]))
png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGP4z8DwH4QZYAwAR8oH+WdZbrcAAAAASUVORK5CYII="
wav = "UklGRiQAAABXQVZFZm10IBAAAAABAAEARKwAAIhYAQACABAAZGF0YQAAAAA="
pdf = "JVBERi0xLjQKMSAwIG9iajw8Pj5lbmRvYmoKJSVFT0YK"
raw_bin = "UEsDBAoAAAAAAP//AAAAAAAAAAAAAAAAAA=="
r = call("session/prompt", {"sessionId": sid, "prompt": [
    {"type": "text", "text": "edit it"},
    {"type": "image", "mimeType": "image/png", "data": png},
    {"type": "audio", "mimeType": "audio/wav", "data": wav},
    {"type": "resource", "resource": {"uri": "file:///docs/spec.pdf", "mimeType": "application/pdf", "blob": pdf}},
    {"type": "resource", "resource": {"uri": "file:///docs/data.zip", "mimeType": "application/zip", "blob": raw_bin}},
]})
print("prompt accepted:", "result" in r)
pump_until(idle(sid))
bad = call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "x"}, {"type": "image", "mimeType": "image/png", "data": "aGVsbG8="}]})
print("bad image rejected:", bad.get("error", {}).get("message", ""))
bad_audio = call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "x"}, {"type": "audio", "mimeType": "audio/wav", "data": "aGVsbG8="}]})
print("bad audio rejected:", bad_audio.get("error", {}).get("message", ""))
for q in perms:
    tc = q["subject"].get("toolCall", {})
    diff = "".join(c["content"]["text"] for c in tc.get("content", []))
    print("permission:", q["title"], "| always:", [o["name"] for o in q["options"] if o["optionId"] == "always"], "| diff:", "+new line" in diff)
p.stdin.close(); p.wait(timeout=10)
