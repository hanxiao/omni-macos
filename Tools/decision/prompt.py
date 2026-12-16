"""The decision prompt as jina-decision-v1's own code builds it (modeling.py, prepare_decision_inputs).

The official functions are used as they are: `official(model_dir)` loads the checkpoint's modeling.py
and returns `prepare(request) -> [(input_ids, kind, options)]`, one prompt per question.
"""
import importlib.util
import sys


def official(model_dir: str):
    from transformers import AutoTokenizer
    spec = importlib.util.spec_from_file_location("jina_decision_modeling", f"{model_dir}/modeling.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    tok = AutoTokenizer.from_pretrained(model_dir)

    def prepare(request):
        out = []
        for inputs, questions in mod.prepare_decision_inputs(request, tok, 262144):
            q = questions[0]
            out.append((inputs["input_ids"][0].tolist(), q.type, list(q.options)))
        return out

    return prepare, tok, mod
