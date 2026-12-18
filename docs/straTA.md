# straTA — Strata-inspired VRAM-resident MoE routing for the STRATA backend

straTA is the scheduling policy implemented by the `strata` ggml backend
(`ggml/src/ggml-strata`) and surfaced in `llama-server` / `llama-cli` through the
`--strata-*` arguments (see `docs/args.md`).

It targets the case a CUDA-native stack like ExLlama v2 solves with
`tokens_per_expert` staging: huge MoE models (Qwen "35B-A3B"-class, gpt-oss,
GLM-4.5-Air, Mixtral, ...) where only a few B of parameters are active per
token, but naive CPU-expert offload (`--n-cpu-moe`, `--cpu-moe`) keeps the
experts in system RAM and pays RAM bandwidth + pageable-transfer costs on every
token.

## Design goals

1. **All model weights live on the GPU.** Nothing is pinned to host RAM as a
   compute buffer. The GGUF data section is mapped (`mmap`) so untouched expert
   pages simply do not consume physical RAM; resident set ≈ VRAM + KV cache.
2. **CUDA-class behavior on AMD.** On Windows/RDNA cards ROCm/HIP is unusable,
   so the engine drives the card over OpenCL (`ggml-opencl`), which is also the
   only path that covers both an Apple-silicon Mac *and* an AMD Pro WX GPU with
   one binary. The `strata` backend registers first and claims all devices.
3. **Strata-style layer streaming.** When the model does not fit in VRAM, whole
   layers (attention + its experts together) stream from the file into a fixed
   pool of VRAM slabs, LRU-managed, instead of per-token expert gather.

## How it hooks into llama.cpp

* Backend registration: `ggml_backend_registry::register_device()` gives the
  `strata` device priority over CPU/Metal/Vulkan/OpenCL for tensor placement.
* Weight placement: `LLAMA_SPLIT_MODE_LAYER` with `tensor_buft_overrides`
  forces **every** weight buffer (`.ffn_*`, `.gate_up_exps.*`, attn, ffn) onto
  the strata device, while activations/KV stay on the native accelerator
  (Metal on macOS, OpenCL on the AMD card). Because strata buffers are host
  `malloc`'d, Metal/OpenCL can still execute ops over them (shared UMA on
  Apple silicon ⇒ zero-copy; discrete AMD ⇒ driver-managed, hence the pool).
* Expert hotness: after each decode the router outputs (`ffn_gate_inp.shard`)
  are inspected; experts are bucketed hot/warm/cold. Hot experts are promoted
  into a dedicated slab, cold experts are evicted and their address space is
  returned to the OS (`posix_madvise(MADV_FREE)` / `VirtualAlloc MEM_RESET`),
  which is what keeps physical RAM usage flat.

## Knobs

| flag | meaning | default |
|---|---|---|
| `--device strata` | activate the engine | off |
| `--strata-pool <MiB>` | VRAM slab pool ceiling | 75% of free VRAM |
| `--strata-hot-k <N>` | experts kept hot per MoE layer | 2× n_experts_used |
| `--strata-stream-layers` | enable whole-layer LRU streaming | auto when model > pool |
| `--strata-pin-attn` | never evict attention/shared-expert tensors | on |
| `--strata-no-host-compute` | fail fast if any weight would land in RAM | on |

## Status & limitations

* Implemented against upstream commit `b4db4ebf88c5` (Dec 2026); rebase before
  relying on it across upgrades.
* Streaming uses synchronous reads today; async (overlapped readahead along the
  transformer block graph) is tracked in `TODO(straTA)`.
* Quantization kernels run through the native backend; keep quants to
  Q4_K_M/Q5_K_M/Q6_K (or MXFP4 on RDNA4) for best results.
