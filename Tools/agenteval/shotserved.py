"""shotserved.py [rounds] [port]: what serving screenshots costs, over an instance's MCP endpoint.

An isolated instance that holds indexed shots (perf-script `shotfeed`), port 51399 by default.
Each round: 20 searches scoped to omni://screenshots, the same with their inline pictures, ten
whole reads oldest first and newest first (the second is a jump into the video each time) and ten
region reads. One line a journey: n, total, p50, p90 in ms, and the bytes of the last answer.
Numbers: docs/screenshots.md, "Out of the video faster".

    uv run Tools/agenteval/shotserved.py 3
"""
import json
import re
import sys
import time
import urllib.request

ROUNDS = int(sys.argv[1]) if len(sys.argv) > 1 else 2
URL = f"http://127.0.0.1:{sys.argv[2] if len(sys.argv) > 2 else 51399}/mcp"
FOLDER = "omni://screenshots"


def call(name, args):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                       "params": {"name": name, "arguments": args}}).encode()
    req = urllib.request.Request(URL, data=body, headers={"Content-Type": "application/json"})
    t = time.perf_counter()
    with urllib.request.urlopen(req, timeout=120) as r:
        raw = r.read()
    return (time.perf_counter() - t) * 1000, raw


def journey(label, calls):
    times, last = [], b""
    for name, args in calls:
        ms, last = call(name, args)
        times.append(ms)
    o = sorted(times)
    if not o:
        print(f"{label}: nothing to ask")
        return last
    print(f"{label}: n={len(o)} total={sum(o):.0f} ms p50={o[len(o) // 2]:.1f} "
          f"p90={o[min(len(o) - 1, len(o) * 9 // 10)]:.1f} last={len(last)} bytes")
    return last


first = journey("warm-up search", [("search", {"query": "import Foundation source", "folder": FOLDER, "top_k": 10})])
text = " ".join(c.get("text", "") for c in json.loads(first).get("result", {}).get("content", []))
links = sorted(set(re.findall(r"omni://screenshots/[0-9]{14}(?:/[0-9]+)?", text)))[:10]
print("links:", len(links))
for rnd in range(ROUNDS):
    journey("20 searches of the shots",
            [("search", {"query": f"editor source swift {i} {rnd}", "folder": FOLDER, "top_k": 10}) for i in range(20)])
    journey("20 searches, ten pictures each",
            [("search", {"query": f"browser field notes {i} {rnd}", "folder": FOLDER, "top_k": 10, "include_images": True})
             for i in range(20)])
    journey("whole reads", [("read_file", {"path": link}) for link in links])
    journey("whole reads, back to front", [("read_file", {"path": link}) for link in reversed(links)])
    journey("region reads", [("read_file", {"path": link, "region": [0, 0, 0.5, 0.5]}) for link in links])
