"""The funnel's recall on a real index: python3 Tools/bench/recall.py <exact.json> <funnel.json>, both from `omni-verify topreal`."""
import json, sys

exact, funnel = (json.load(open(p)) for p in sys.argv[1:3])
assert exact["bits"] == 0 and funnel["bits"] == 1 and exact["rows"] == funnel["rows"], "one exact and one one-bit run of the same index"
pairs = [(set(a), set(b), a[0] == b[0]) for a, b in zip(exact["top"], funnel["top"]) if a]
print(f"{len(pairs)} queries over {exact['rows']:,} rows: recall@10 {100 * sum(len(a & b) for a, b, _ in pairs) / sum(len(a) for a, _, _ in pairs):.1f}%, "
      f"the same first answer {100 * sum(s for *_, s in pairs) / len(pairs):.1f}%")
