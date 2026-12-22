"""Media fixtures for a checkpoint from its official PyTorch model, for `omni-verify mediaparity`.

The MLX exports on Hugging Face (jina-embeddings-v5.1-omni-*-retrieval-mlx) say they were never
run on Apple silicon, so the reference for a new checkpoint is the PyTorch repository it was
exported from, not its model.py. The tower INPUTS are the ones the v5 fixtures already pin down
(Fixtures/image_ref, video_ref, audio_ref: pixel values and mel features prepared the way the
reference processors prepare them), so the only thing that differs between this and the Swift
side is the weights and the code that runs them.

The token sequence is the one the app builds: "Document: " (no specials), the media run with its
wrapper tokens where the model has them, then the tokenizer's own text suffix (Nano's
end-of-text; nothing for Small), so media pool where text pools (OmniTextEncoder.suffixTokenIds).

Run in the mls venv (torch, transformers 5.x):
    cd ~/Documents/mls && uv run python ~/Documents/omni-macos/Tools/gen_torch_fixtures.py \
        <torch repo snapshot> <out dir>
"""

import json
import os
import sys

import numpy as np
import torch
from safetensors.numpy import load_file, save_file
from tokenizers import Tokenizer
from transformers import AutoModel

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIX = os.path.join(HERE, "Fixtures")


def main(repo: str, out: str) -> None:
    os.makedirs(out, exist_ok=True)
    cfg = json.load(open(os.path.join(repo, "config.json")))
    tok = Tokenizer.from_file(os.path.join(repo, "tokenizer.json"))
    prefix = tok.encode("Document: ", add_special_tokens=False).ids
    bare = tok.encode("x", add_special_tokens=False).ids
    full = tok.encode("x", add_special_tokens=True).ids
    suffix = full[len(full) - full[::-1].index(bare[-1]):] if len(full) > len(bare) else []

    image_tok = cfg.get("image_token_id", cfg.get("image_token_index"))
    # Nano's processor writes a video's rows as image tokens (modeling_llava_eurobert_audio.py).
    video_tok = cfg.get("video_token_id", image_tok)
    vs, ve = cfg.get("vision_start_token_id"), cfg.get("vision_end_token_id")
    wrap = lambda run: ([vs] if vs is not None else []) + run + ([ve] if ve is not None else [])

    # .float() as well as dtype: Small's config pins its vision tower to bf16, and loading with
    # dtype=float32 left it there - a bf16 oracle, 0.9975 against an fp32 port that matched a
    # float64 patch embedding to 2e-6 (index.md, "v5.1").
    model = AutoModel.from_pretrained(repo, trust_remote_code=True, dtype=torch.float32).float().eval()

    def embed(ids, **kw):
        ids_t = torch.tensor([ids])
        with torch.no_grad():
            v = model.embed(input_ids=ids_t, attention_mask=torch.ones_like(ids_t), **kw)
        return v[0].float().numpy()

    img = load_file(os.path.join(FIX, "image_ref.safetensors"))
    grid = img["grid_thw"].astype(np.int64)
    n = int(grid.prod()) // 4
    ids = prefix + wrap([image_tok] * n) + suffix
    e = embed(ids, pixel_values=torch.from_numpy(img["pixel_values"]), image_grid_thw=torch.from_numpy(grid))
    save_file({"pixel_values": img["pixel_values"], "grid_thw": img["grid_thw"],
               "input_ids": np.array([ids], dtype=np.int32), "embedding": e[None]},
              os.path.join(out, "image.safetensors"))
    print(f"image: {len(ids)} tokens, {n} media")

    vid = load_file(os.path.join(FIX, "video_ref.safetensors"))
    grid = vid["grid_thw"].astype(np.int64)
    n = int(grid.prod()) // 4
    ids = prefix + wrap([video_tok] * n) + suffix
    e = embed(ids, pixel_values_videos=torch.from_numpy(vid["pixel_values_videos"]),
              video_grid_thw=torch.from_numpy(grid))
    save_file({"pixel_values": vid["pixel_values_videos"], "grid_thw": vid["grid_thw"],
               "input_ids": np.array([ids], dtype=np.int32), "embedding": e[None]},
              os.path.join(out, "video.safetensors"))
    print(f"video: {len(ids)} tokens, {n} media")

    aud = load_file(os.path.join(FIX, "audio_ref.safetensors"))
    feats = aud["input_features"]                     # [128, T]
    frames = int(aud["feature_lens"][0])
    padded = np.zeros((1, feats.shape[0], 3000), dtype=np.float32)
    padded[0, :, :frames] = feats[:, :frames]
    mask = np.zeros((1, 3000), dtype=np.int64)
    mask[0, :frames] = 1
    after = (frames - 1) // 2 + 1
    n = (after - 2) // 2 + 1
    ids = prefix + [cfg["audio_start_token_id"]] + [cfg["audio_token_id"]] * n + [cfg["audio_end_token_id"]] + suffix
    e = embed(ids, input_features=torch.from_numpy(padded), feature_attention_mask=torch.from_numpy(mask))
    save_file({"input_features": feats, "feature_lens": aud["feature_lens"],
               "input_ids": np.array([ids], dtype=np.int32), "embedding": e[None]},
              os.path.join(out, "audio.safetensors"))
    print(f"audio: {len(ids)} tokens, {n} media; prefix {prefix} suffix {suffix}")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
