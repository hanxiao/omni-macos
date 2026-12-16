"""Reference answers from the official checkpoint: torch, bf16, the model's own modeling.py.

    python Tools/decision/ref_dump.py <hf model dir> <requests.jsonl> <out.jsonl> [--hidden <npz>] [--limit N] [--device mps|cpu]

One line a question: the prompt's ids and the raw marker scores (before the temperature).
"""
import argparse
import json
import time

import torch
from transformers import AutoModelForDecision, AutoTokenizer

ap = argparse.ArgumentParser()
ap.add_argument("model"); ap.add_argument("requests"); ap.add_argument("out")
ap.add_argument("--hidden"); ap.add_argument("--limit", type=int, default=0)
ap.add_argument("--device", default="mps"); ap.add_argument("--dtype", default="bfloat16")
a = ap.parse_args()

model = AutoModelForDecision.from_pretrained(a.model, trust_remote_code=True, dtype=a.dtype).to(a.device).eval()
tok = AutoTokenizer.from_pretrained(a.model)
# modeling.py parses questions with a bare DecisionConfig, whose default labels are A-Z: 26 options at
# most. The head has 255 choice rows, so every label is given and the rest of its code is used as it is.
import sys
mod = sys.modules[type(model).__module__]
base = mod.DecisionConfig
mod.DecisionConfig = lambda: base(labels={"choice": list(mod.CHOICE_MARKERS), "score": list(mod.LEVEL_MARKERS)})
rows = [json.loads(l) for l in open(a.requests)]
if a.limit: rows = rows[: a.limit]
saved = {}
with open(a.out, "w") as f, torch.no_grad():
    for i, row in enumerate(rows):
        req = {"state": row["state"], "questions": row["questions"]}
        for inputs, questions in model.decision_config.prepare_inputs(req, tok):
            q = questions[0]
            n = len(q.options)
            kind = type(q).questions_types.index(q.type)
            inputs = {k: v.to(a.device) for k, v in inputs.items() if hasattr(v, "to")}
            hooks, states = [], []
            if a.hidden and i < 4:
                for layer in model.model.language_model.layers:
                    hooks.append(layer.register_forward_hook(
                        lambda m, x, y: states.append((y[0] if isinstance(y, tuple) else y)[0, -1].float().cpu())))
            t = time.time()
            logits = model(input_ids=inputs["input_ids"], marks=inputs["marks"][None],
                           num_options=torch.tensor([[n]]), question_type_ids=torch.tensor([[kind]])).logits.float().cpu()
            for h in hooks: h.remove()
            if states: saved[f"{i}.{q.name}"] = torch.stack(states).numpy()
            f.write(json.dumps({"row": i, "id": row.get("id"), "q": q.name, "type": q.type, "ids": inputs["input_ids"][0].tolist(),
                                "options": list(q.options), "scores": logits.tolist(), "ms": round((time.time() - t) * 1000)}) + "\n")
        f.flush()
if a.hidden:
    import numpy as np
    np.savez(a.hidden, **saved)
