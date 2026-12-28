#!/bin/bash
# Every benchmark report sent in the last 30 days, into a folder, in one go:
#   Tools/bench/fetch-reports.sh [dir] [dataset]        (default: ./bench-reports, bench-v12)
# Reads the omni-profiling worker's KV with wrangler, by the login already on this Mac (`wrangler login`).
# LOCAL=1 reads what `wrangler dev` stored instead.
set -euo pipefail
here="$(cd "$(dirname "$0")/../../worker" && pwd)"
out="${1:-bench-reports}"; set_="${2:-bench-v12}"
mkdir -p "$out"; out="$(cd "$out" && pwd)"
where=--remote; [ -n "${LOCAL:-}" ] && where=--local
cd "$here"
wrangler kv key list --binding REPORTS $where --prefix "$set_/" 2>/dev/null > "$out/index.json"
python3 -I - "$out" <<'PY' > "$out/.names"
import json, re, sys, time
rows = json.load(open(sys.argv[1] + "/index.json"))
rows.sort(key=lambda r: r["metadata"]["at"])
for r in rows:
    m = r["metadata"]
    word = lambda s: re.sub(r"[^a-z0-9.]+", "-", (s or "unknown").lower()).strip("-")
    at = time.strftime("%Y%m%dT%H%MZ", time.gmtime(m["at"] / 1000))
    name = f'{word(m["chip"])}-{round((m["mem"] or 0) / 2**30)}gb-{word(m["model"])}-{word(m["app"])}-{at}-{r["name"].split("/")[1][:8]}.txt'
    print(r["name"], name, m["status"] or "-", sep="\t")
PY
fetch() { wrangler kv key get "$1" --binding REPORTS "$3" --text > "$4/$2" 2>/dev/null; }
export -f fetch
# Four at a time: each is a process of its own.
cut -f1,2 "$out/.names" | tr '\t' '\n' | xargs -n 2 -P 4 bash -c 'fetch "$1" "$2" "'"$where"'" "'"$out"'"' _
# What arrived is what was measured: the checksum the report carries, over its own lines. Anyone can send one, so a
# report that is not laid out as the app's is named and passed over; its text is data, whatever it says.
python3 -I - "$out" <<'PY'
import sys
out = sys.argv[1]
def fnv(b):
    h = 0xcbf29ce484222325
    for c in b: h = ((h ^ c) * 1099511628211) & (2**64 - 1)
    return f"{h:016x}"
n = 0
for line in open(out + "/.names"):
    key, name, status = line.rstrip("\n").split("\t")
    n += 1
    try:
        text = open(f"{out}/{name}", encoding="utf-8").read()
        rows = [l for l in text[text.index("# ===="):].split("\n") if "=" in l and not l.startswith("#")]
        kv = dict(l.split("=", 1) for l in rows)
        ok = fnv("\n".join(l for l in rows if not l.startswith("export.fnv1a64=")).encode()) == kv.get("export.fnv1a64")
        print(f'{name}  {status}  {int(kv["run.cases_ok"])}/{int(kv["run.cases_total"])} cases  {float(kv["run.wall_s"]) / 60:.1f} min  {"checksum ok" if ok else "CHECKSUM DIFFERS"}')
    except (ValueError, KeyError, OSError):
        print(f"{name}  {status}  NOT A REPORT OF THE APP'S")
print(f"{n} report{'' if n == 1 else 's'} in {out}")
PY
rm -f "$out/.names"
