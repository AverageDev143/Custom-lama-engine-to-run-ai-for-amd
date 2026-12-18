# Strata-inspired memory and runtime features

This branch adds a Windows launcher and documents capabilities already present in
this llama.cpp snapshot. It does not copy Strata's independent runtime or claim
that this fork has Strata's custom model packs.

## What the launcher configures

- Automatic memory fitting with --fit on and a configurable --fit-target margin.
- MoE expert placement/cache fitting with --moe-cache-fit. llama.cpp chooses
  expert CPU placement, GPU expert-cache size, load mode, thread counts, and
  batch sizes from available memory and CPU resources.
- Lazy tensor loading with --lazy-mode auto for supported large tensors. This
  requires memory mapping.
- Live monitoring: --metrics exposes Prometheus-compatible counters at
  /metrics; --slots exposes active slot state at /slots.
- Local API safety: binds to 127.0.0.1 by default, not the LAN.

## Windows (Legion Go + Radeon Pro WX 8200 eGPU)

From the repository root in PowerShell:

    .\scripts\amd-local-launch.ps1 "D:\Models\your-model.gguf"

The script prints CPU/RAM/GPU inventory and llama.cpp's actual --list-devices
output before starting. The latter is authoritative for the devices supported
by the binary you built.

For the WX 8200, build with a backend that supports the installed driver and
toolchain. Do not assume ROCm support for every Windows/driver version; Vulkan
may be the practical route. If the eGPU link is limiting performance, test a
small CPU cache-miss share:

    $env:LLAMA_MOE_CACHE_CPU_SHARE = "0.15"
    .\scripts\amd-local-launch.ps1 "D:\Models\your-model.gguf"

This setting is experimental, not a guaranteed speedup. Compare it against the
default with identical prompts and context.

## macOS (Mid-2015 Intel MacBook Pro)

Build a CPU-capable binary first. Metal availability for the Radeon R9 M370X
depends on the OCLP/macOS driver stack and exact build. The launcher does not
force Metal or assume the AMD dGPU is supported. Check llama-server --list-devices.

## macOS launcher

The POSIX launcher is available for the Intel MacBook and Linux:

    chmod +x scripts/amd-local-launch.sh
    ./scripts/amd-local-launch.sh "/Users/you/Models/model.gguf"

It prints the detected CPU, memory, graphics summary (where available), and
llama.cpp device list before launching.



## Automatic local model discovery

Both launchers can scan known local model stores and let you select a GGUF
without copying or moving it:

- LM Studio: `~/.lmstudio/models/` (current layout), plus legacy/community
  locations `~/.cache/lm-studio/models/` and `~/lm-studio/models/`.
- Unsloth Studio / Hugging Face Hub: `~/.cache/huggingface/hub/`, or the
  configured `HF_HOME` / `HF_HUB_CACHE` location.
- Extra folders: set `LOCAL_AI_MODEL_PATHS` to a semicolon-separated list on
  Windows or a colon-separated list on macOS/Linux.

Windows:

    .\scripts\amd-local-launch.ps1

macOS:

    ./scripts/amd-local-launch.sh

To list all discovered files (including Transformers safetensors checkpoints):

    python scripts/discover-local-models.py

The launcher filters to GGUF because this project launches llama.cpp. The
scanner also reports safetensors and Transformers weight files so they are
visible, but those formats are not directly loadable by this GGUF launcher.
Discovery is read-only: it never copies, renames, deletes, or modifies models.
LM Studio's documented default model layout is `~/.lmstudio/models/publisher/model/`;
Unsloth Studio normally uses the Hugging Face Hub cache. If you changed either
application's model directory, add that directory with `LOCAL_AI_MODEL_PATHS`.

## Model notes

- Qwen4-35B-A3B: A3B active parameters do not mean all weights fit in 8 GiB
  VRAM. Embedding/auxiliary tensors and KV cache also consume memory. Use a
  compatible GGUF and start with a modest context.
- Inkling 2 Mini: requires its supported architecture, tokenizer/template, and
  any model-specific auxiliary files. A generic launcher cannot add model
  architecture support missing from this llama.cpp revision.
- Start with one parallel slot. More slots increase KV-cache demand.

## Benchmarking fairly

1. Keep model file, quantization, prompt, context, and generation length fixed.
2. Record prompt-processing speed and generation tokens/s separately.
3. Compare default cache behavior against CPU cache-miss shares of 0.10 and 0.20.
4. Watch /metrics, /slots, OS memory pressure, and GPU utilization.
5. Repeat each run at least three times after warm-up.

These are conservative launch helpers, not a substitute for hardware testing.
They do not yet implement Strata-style frequency-based expert LRU caching or a
custom on-disk expert store.
