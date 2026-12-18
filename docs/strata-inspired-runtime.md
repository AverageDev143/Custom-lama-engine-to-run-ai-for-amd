# Strata-inspired memory and runtime features

This branch adds protected Windows and POSIX launchers plus a memory preflight.
The engine remains llama.cpp; this is not a claim that Strata's separate runtime
or its expert-wavefront scheduler has been ported.


## Model architecture support in this source snapshot

The checked-out source contains registered model implementations for both target
families: Qwen4-Exp (`src/models/qwen4exp.cpp`) and Inkling2
(`src/models/inkling2.cpp`, plus the loop variant). The architecture registry and
model factory map these GGUF architecture IDs to their implementations. This is
stronger than merely having model names in a scanner, but it is not a guarantee
that every community conversion or quantization loads correctly: tensor names,
metadata, tokenizer files, and any required auxiliary tensors must match the
format this revision expects. Use a validated GGUF build and keep the original
model files unchanged.

## Crash-resistance and memory guardrails

Both launchers first run `scripts/preflight-model.py`, then keep `scripts/runtime-guard.py` supervising the live server:

- Reads available and total physical RAM using native Windows, macOS, or Linux
  interfaces; no third-party Python packages are required.
- Stops by default if available physical RAM is below 2.5 GiB, leaving room for
  the OS, drivers, browser, and server. An explicit override is possible but
  carries risk.
- Reduces the starting context based on currently available RAM (maximum 4096
  by default); low-memory systems start at 1024 or 2048 when appropriate.
- If the GGUF file is much larger than currently available RAM, requires an
  explicit typed confirmation because paging can make the system unresponsive.
- Starts with one parallel slot, batch size 256, micro-batch size 128, automatic
  VRAM fitting, and a 1 GiB fit margin by default.
- Keeps the server bound to `127.0.0.1`.

Windows override (not recommended):

    .\\scripts\\amd-local-launch.ps1 -AllowLowMemory

macOS/Linux override (not recommended):

    LOCAL_AI_ALLOW_LOW_MEMORY=1 ./scripts/amd-local-launch.sh

The preflight is intentionally conservative but cannot know the exact VRAM
available to every driver or predict the full working set of every GGUF. The
server's `--fit` handles device-memory fitting; it does not make host RAM
unlimited. The preflight is only the first filter. The runtime supervisor then polls actual OS-reported available RAM every second and stops the model at 3 GiB free while loading or 2 GiB free after /health reports ready. Thresholds are configurable. This reduces risk, not guarantee zero crashes. Do not disable
the OS page file/swap, do not force memory locking, and close memory-heavy apps
before loading a large MoE checkpoint.

## What the launcher configures

- Automatic memory fitting with --fit on and a configurable --fit-target margin.
- MoE expert placement/cache fitting with --moe-cache-fit. llama.cpp chooses
  expert CPU placement, GPU expert-cache size, load mode, thread counts, and
  batch sizes from available memory and CPU resources.
- Lazy tensor loading with --lazy-mode auto for supported large tensors. This
  requires memory mapping.
- Live monitoring: --metrics exposes Prometheus-compatible counters at
  /metrics; --slots exposes active slot state at /slots.
- Live memory guard: supervises loading and inference and stops the model before the configured free-RAM floor is crossed.
- Context compaction: the separate gateway at port 9932 counts the fully rendered chat prompt with the model tokenizer, summarizes older turns, and preserves recent turns.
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
without copying or moving it. The selected model is preflighted before launch:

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



## MoE cache already implemented by this llama.cpp revision

This checkout already contains a substantial adaptive MoE expert-cache implementation in
`src/llama-moe-cache.cpp`; it is not something the launcher needs to recreate:

- A combined recency/frequency (CRF) policy with decayed expert-use counts and
  multiple LRU frequency classes. The current half-life is 128 generated tokens,
  and the use history survives cache evictions.
- A per-device expert cache with host slot maps, selected-expert planning, hit/miss
  tracking, and protection against evicting experts selected by the current batch.
- Optional CPU execution of a share of cache misses while the device computes the
  cached experts, when CPU threads are available. `LLAMA_MOE_CACHE_CPU_SHARE`
  controls this share; tune it carefully because CPU contention can reduce speed.
- A pipelined direct-I/O reader for mmap-backed expert weights when mapped expert
  data is larger than the remaining page-cache budget. It uses worker threads,
  pinned staging slots, and asynchronous uploads; this reads the original model
  file and is not a separate custom expert database.
- Host-page pinning is bounded: the implementation limits pinned pages to at most
  half of physical RAM minus a 4 GiB reserve, subject to current free memory.
  Direct I/O is selected automatically when the unpinned mapped expert set is
  larger than roughly 1.2 times available memory; `LLAMA_MOE_CACHE_DIRECT_IO`
  can override the choice.
- Runtime logs report expert-cache hits, misses, CPU misses, hit rate, uploaded
  bytes, and direct-I/O bytes. Use those measurements before changing CPU share
  or cache settings.

The launcher enables `--moe-cache-fit`, which lets llama.cpp choose expert CPU
placement, cache size, load mode, and thread counts from available memory and
CPU resources. The launcher deliberately caps batch size at 256 and micro-batch
at 128 for stability instead of leaving those two values to auto-tuning. This is
the main adaptive performance path already present in the engine.

This is not identical to Strata's standalone scheduler. Strata describes an
expert-ticket wavefront, multi-request expert aggregation, admission contracts,
and peer execution; its architecture page explicitly distinguishes target
design from implemented behavior. Those are separate engine-level projects and
should not be claimed as implemented here. The AMD Strata HIP guide also lists
specific supported GPU architectures; it does not list gfx900 / Vega 10.

## Performance expectations and hardware compatibility

Do not interpret isolated Strata screenshots as a 70 tok/s promise for a 4 GB
GPU. One published 4 GB GTX 1050 Ti result is for **Qwen3.6-35B-A3B**, not
Qwen4: it reports about 24.5 decode tok/s at an 8K prompt with 48 GB system
RAM. A separate Qwen4-35B-A3B report measured roughly 62-72 decode tok/s on a
12 GB RTX 2060 with 48 GB system RAM, an MTP draft layer, and an optimized
Strata runtime. Prefill tok/s and decode tok/s are different measurements.

The Radeon Pro WX 8200 is Vega 10 / gfx900 with 8 GB HBM2. Current Strata HIP
documentation lists RDNA2/3/4 architectures for its normal AMD path and treats
gfx906 as a separate compatibility build; gfx900 is not listed as supported.
Do not assume that Strata's optimized AMD engine can run on this card without
a dedicated port and validation.

The Legion Go's shared system memory is also a hard constraint. Qwen4-35B-A3B
needs substantial memory for the full weight set, expert arena, embeddings,
KV cache, and runtime. Expert caching reduces VRAM demand; it does not make
the complete model disappear from RAM or disk. If available host RAM is below
the model's working-set requirement, paging from SSD can make generation
extremely slow or fail. The launcher therefore does not promise 70 tok/s or
claim that a model fits solely because its active parameter count is 3B.

A closer Strata-class port would still require the separate wavefront scheduler,
request-level expert-ticket aggregation, admission contracts, and validated
model-specific speculative/MTP execution. The current llama.cpp cache already
provides adaptive expert recency/frequency eviction, CPU/GPU miss sharing, and
pipelined direct-I/O uploads; do not confuse those implemented mechanisms with
the additional Strata scheduler design.

## Benchmarking fairly

1. Keep model file, quantization, prompt, context, and generation length fixed.
2. Record prompt-processing speed and generation tokens/s separately.
3. Compare default cache behavior against CPU cache-miss shares of 0.10 and 0.20.
4. Watch /metrics, /slots, OS memory pressure, and GPU utilization.
5. Repeat each run at least three times after warm-up.

These safeguards and context compaction still require real model testing on the target hardware. The RAM guard cannot prevent every GPU driver failure or hardware-level reset.
