"""Token ids for labelled questions, from the official prompt code: prepare_bench.py <hf model dir> <in.jsonl> <out.jsonl>"""
import json
import sys

from prompt import official
from transformers.decision.configuration_utils import DecisionConfig

OFFSET = {"choice": 0, "score": 255, "noul": 265}
prepare, tok, mod = official(sys.argv[1])
mod.DecisionConfig = lambda: DecisionConfig(labels={"choice": list(mod.CHOICE_MARKERS), "score": list(mod.LEVEL_MARKERS)})
with open(sys.argv[3], "w") as f:
    for line in open(sys.argv[2]):
        r = json.loads(line)
        (ids, kind, options), = prepare({"state": r["state"], "questions": r["questions"]})
        if len(ids) > 8192: continue
        f.write(json.dumps({"id": r["id"], "family": r["family"], "type": kind, "offset": OFFSET[kind], "options": options,
                            "expected": next(iter(r["expected"].values())), "ids": ids}) + "\n")
