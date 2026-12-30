#!/usr/bin/env python3
"""Writes the list of model files the phone downloads, pinned to a revision and with the hash of each file.

Run it only to change models or versions, and review the result: the app trusts exactly what is listed.
"""

import hashlib
import json
import pathlib
import urllib.request

HUB = "https://huggingface.co"
OUTPUT = pathlib.Path(__file__).parent.parent / "Packages/ProcessingCore/Sources/ProcessingCore/Resources/models.json"
# repository, revision, folder on the phone, wanted paths (a trailing slash means the whole folder)
WANTED = [
    ("FluidInference/cohere-transcribe-2.0-nano-coreml", "e7abe35295a4d6e7cea3d8c81655f7223f10b31f", "transcriber", [
        "q8/alignment_tokenizer.json", "q8/vocab.json", "q8/cohere_alignment_head.mlmodelc/",
        "q8/cohere_cross_kv.mlmodelc/", "q8/cohere_decoder_cache_external_v5_int8.mlmodelc/",
        "q8/cohere_encoder_v3.mlmodelc/"]),
    ("FluidInference/nemotron-3-diarization-coreml", "25a90f97f254428d4b30374b76af9c74fdee8327", "speakers", [
        "learnable_sil_emb.bin", "pre_encode_proj_t.bin", "split/Nemotron3Diarizer_c128_split_w8a8.mlmodelc/"]),
    ("FluidInference/speaker-diarization-coreml", "7eab74f3463c736418d0eb10296261ae581146c9", "voices", [
        "Embedding.mlmodelc/", "FBank.mlmodelc/", "PldaRho.mlmodelc/", "Segmentation.mlmodelc/",
        "plda-parameters.json"]),
]


def fetch(url: str) -> bytes:
    with urllib.request.urlopen(url, timeout=60) as answer:  # noqa: S310 (fixed https host)
        return answer.read()


files = []
for repository, revision, folder, wanted in WANTED:
    listing = json.loads(fetch(f"{HUB}/api/models/{repository}/revision/{revision}?blobs=true"))
    assert listing["sha"] == revision
    for item in listing["siblings"]:
        path = item["rfilename"]
        if not any(path == want or (want.endswith("/") and path.startswith(want)) for want in wanted):
            continue
        url = f"{HUB}/{repository}/resolve/{revision}/{path}"
        digest = (item.get("lfs") or {}).get("sha256") or hashlib.sha256(fetch(url)).hexdigest()
        local = path.removeprefix("q8/").removeprefix("split/")
        files.append({"url": url, "path": f"{folder}/{local}", "bytes": item["size"], "sha256": digest})

OUTPUT.write_text(json.dumps(files, indent=2) + "\n")
print(len(files), "files,", round(sum(file["bytes"] for file in files) / 1e6), "MB")
