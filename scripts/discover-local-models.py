#!/usr/bin/env python3
"""Discover local GGUF and Transformers models without moving or modifying files."""
from __future__ import annotations

import argparse
import json
import os
import platform
from pathlib import Path

WEIGHT_SUFFIXES = {".gguf", ".safetensors", ".bin", ".pt", ".pth"}
MAX_DEPTH = 10


def default_roots() -> list[tuple[str, Path]]:
    home = Path.home()
    roots: list[tuple[str, Path]] = []
    def add(label: str, value: str | Path | None) -> None:
        if value:
            p = Path(value).expanduser()
            if p not in [x[1] for x in roots]:
                roots.append((label, p))
    # LM Studio supports a configurable model directory. Scan its current
    # default plus the documented legacy/community paths because existing
    # installations may still use those locations.
    add("LM Studio", home / ".lmstudio" / "models")
    add("LM Studio (legacy)", home / ".cache" / "lm-studio" / "models")
    add("LM Studio (legacy)", home / "lm-studio" / "models")
    # Unsloth Studio uses the Hugging Face Hub cache by default. Respect the
    # same override precedence as huggingface_hub: HF_HUB_CACHE, then HF_HOME,
    # then XDG_CACHE_HOME, then the platform default.
    hf_hub = os.environ.get("HF_HUB_CACHE")
    hf_home = os.environ.get("HF_HOME")
    xdg = os.environ.get("XDG_CACHE_HOME")
    if hf_hub:
        add("Unsloth / Hugging Face", hf_hub)
    elif hf_home:
        add("Unsloth / Hugging Face", Path(hf_home).expanduser() / "hub")
    else:
        cache_root = Path(xdg).expanduser() if xdg else home / ".cache"
        add("Unsloth / Hugging Face", cache_root / "huggingface" / "hub")
    custom = os.environ.get("LOCAL_AI_MODEL_PATHS", "")
    separator = ";" if os.name == "nt" else os.pathsep
    for item in custom.split(separator):
        if item.strip():
            add("Custom folder", item.strip())
    return roots


def scan_root(label: str, root: Path, max_depth: int) -> list[dict]:
    found: list[dict] = []
    if not root.is_dir():
        return found
    root = root.resolve()
    for current, dirs, files in os.walk(root, followlinks=False):
        current_path = Path(current)
        try:
            depth = len(current_path.relative_to(root).parts)
        except ValueError:
            dirs[:] = []
            continue
        if depth >= max_depth:
            dirs[:] = []
        # HF blob storage is content-addressed; model snapshot symlinks are
        # the user-facing entries and avoid duplicate scans of every blob.
        dirs[:] = [d for d in dirs if d not in {"blobs", ".git", "__pycache__"}]
        for filename in files:
            path = current_path / filename
            suffix = path.suffix.lower()
            if suffix not in WEIGHT_SUFFIXES:
                continue
            try:
                stat = path.stat()
                if not path.is_file() or stat.st_size == 0:
                    continue
                resolved = path.resolve(strict=True)
            except (OSError, RuntimeError):
                continue
            if suffix == ".gguf":
                kind = "GGUF (llama.cpp compatible)"
            elif suffix == ".safetensors":
                kind = "Safetensors (not directly loadable by this launcher)"
            else:
                kind = "Transformers weights (not directly loadable by this launcher)"
            found.append({
                "name": path.name,
                "path": str(resolved),
                "display_path": str(path),
                "source": label,
                "format": kind,
                "extension": suffix,
                "size_bytes": stat.st_size,
                "size_gib": round(stat.st_size / (1024 ** 3), 2),
            })
    return found


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--format", choices=("all", "gguf"), default="all")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--max-depth", type=int, default=MAX_DEPTH)
    args = parser.parse_args()
    records: list[dict] = []
    seen: set[str] = set()
    for label, root in default_roots():
        for item in scan_root(label, root, max(1, args.max_depth)):
            key = os.path.normcase(item["path"])
            if key in seen:
                continue
            seen.add(key)
            if args.format == "gguf" and item["extension"] != ".gguf":
                continue
            records.append(item)
    records.sort(key=lambda x: (x["source"], x["name"].lower(), x["path"].lower()))
    if args.json:
        print(json.dumps(records, indent=2))
        return 0
    if not records:
        print("No local model weight files found in the known LM Studio / Hugging Face cache folders.")
        print("Set LOCAL_AI_MODEL_PATHS to include other folders.")
        return 0
    for index, item in enumerate(records, 1):
        print(f"[{index}] {item['name']} | {item['size_gib']} GiB | {item['source']}")
        print(f"    {item['format']}")
        print(f"    {item['display_path']}")
    print(f"\nFound {len(records)} model file(s).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
