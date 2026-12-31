"""Verify the official Mistral 5 Nano weights and expose them to Spark and vLLM.

The checkpoint uses Mistral's own format and has no config.json, which Spark needs
to profile a model. This links the pinned Hugging Face snapshot into the bundle's
directory and adds a small config.json. vLLM still reads params.json.
"""

import hashlib
import json
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from huggingface_hub import snapshot_download

REPO = "mistralai/NemoChonk-Nano-95B-A7B-Preview"
REVISION = "001e8a39c5a0559a4da5683056bcc5547f0a2a18"
SHA256 = {
    "consolidated-00001-of-00004.safetensors": "f7a6ffbcbe96242076b318ede8d13e9e38564722a32408d8518a8120ba25ba3e",
    "consolidated-00002-of-00004.safetensors": "6b7d762f3d42c0814af95b8072eeb80cf6fdf84bce5a11872cc76d8d7b5f156e",
    "consolidated-00003-of-00004.safetensors": "c223213ae9037270e62d21d140c9df7dea0811c7f7cd5586b2cb1eeb59e3e1c5",
    "consolidated-00004-of-00004.safetensors": "259048d286b6ba23b26c9664336be73976a7d9f296ac975420152c9a26b5bf54",
    "tekken.json": "27aeaa4a09f008272de4fb4636d39e11822ac0fe6b6c7431344a191d8f1bb70c",
}
OTHER = ["consolidated.safetensors.index.json", "params.json"]


def sha256(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def main():
    files = [*SHA256, *OTHER]
    snapshot = Path(snapshot_download(REPO, revision=REVISION, allow_patterns=files))
    print("Checking the SHA-256 of the weights", flush=True)
    with ThreadPoolExecutor(4) as pool:
        digests = dict(zip(SHA256, pool.map(lambda name: sha256(snapshot / name), SHA256)))
    for name, expected in SHA256.items():
        if digests[name] != expected:
            raise SystemExit(f"{name}: SHA-256 is {digests[name]}, expected {expected}")
        print(f"OK {name}", flush=True)

    model = Path(os.environ["SPARK_BUNDLE_DIR"]) / "model"
    model.mkdir(parents=True, exist_ok=True)
    for name in files:
        link = model / name
        link.unlink(missing_ok=True)
        # Relative, so that it resolves both on the host and in the container.
        link.symlink_to(os.path.relpath(snapshot / name, model))

    params = json.loads((snapshot / "params.json").read_text())
    config = {
        "architectures": ["Mistral5ForConditionalGeneration"],
        "model_type": "mistral5",
        "torch_dtype": "bfloat16",
        "max_position_embeddings": params["max_position_embeddings"],
        "vocab_size": params["vocab_size"],
        "num_local_experts": params["moe"]["num_experts"],
        "vision_config": {"image_size": params["vision_encoder"]["image_size"]},
    }
    partial = model / "config.json.partial"
    partial.write_text(json.dumps(config, indent=2) + "\n")
    partial.replace(model / "config.json")


if __name__ == "__main__":
    main()
