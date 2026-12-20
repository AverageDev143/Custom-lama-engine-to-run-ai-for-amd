# AMD Local AI Engine

A Windows-first local inference runtime built on the [Unsloth llama.cpp fork](https://github.com/unslothai/llama.cpp). This branch adds AMD Vulkan launch support, local GGUF discovery, conservative RAM preflight checks, and experimental benchmark-driven speculative decoding selection.

> Experimental: this software reduces avoidable memory pressure but cannot guarantee protection from every GPU driver reset, hardware fault, or sudden allocation spike. Keep a known-good CPU path.

## Features

- Windows PowerShell launcher, local GGUF discovery, and interactive terminal chat.
- Local OpenAI-compatible API with Hermes/client setup helper.
- Available-RAM preflight, adaptive context startup, and a 7 GiB Vulkan allocation budget through llama.cpp memory fitting.
- Vulkan device enumeration and GPU layer offload.
- Automatic speculative selection by measured decode throughput.
- Optional model-specific MTP, DFlash, DSpark, EAGLE-3, LiliCorr, and simple draft candidates.
- Windows Vulkan setup and performance documentation.

## Windows 11 quick start

Requirements: PowerShell 5.1+, Python 3, internet access for the first runtime install, and a compatible AMD Vulkan driver for GPU offload. The launcher checks the Unsloth fork's published release manifest for a Windows x64 Vulkan prebuilt, downloads it into `%LOCALAPPDATA%\AMDLocalAI\llama.cpp\unsloth\`, and verifies the archive against the fork's published SHA-256 manifest before extraction. CPU is used only when explicitly requested or when the selected stable release has no Vulkan artifact. When Smart App Control is enforcing, the installer checks Authenticode status of the runtime EXE/DLL files and stops with a diagnostic if Windows does not report them as valid; it never changes Windows security settings.

Build from a Visual Studio 2022 Developer PowerShell with CMake and Vulkan SDK:

~~~powershell
cmake --preset x64-windows-vulkan-release
cmake --build build-x64-windows-vulkan-release --config Release --target llama-server
.\build-x64-windows-vulkan-release\bin\llama-server.exe --list-devices
~~~

Confirm that the intended Radeon GPU appears. A Vulkan build alone does not prove the eGPU is selected or faster.

Launch with the short entry point (it discovers local GGUF models and prompts you to choose one if no model is supplied):

~~~powershell
.\run-ai.ps1
~~~

For Vulkan, the launcher leaves context size and GPU layer placement unset so llama.cpp `--fit` can select the largest context and offload layout that fit the device memory. The default `unsloth` runtime remains pinned for compatibility and rollback. Use `-RuntimeChannel upstream` to install and test the official stable upstream llama.cpp Vulkan runtime without replacing it: `.\run-ai.ps1 -RuntimeChannel upstream`. The upstream channel is pinned to the non-prerelease `v1.2.0` tag at commit `7b923e60af99239b876f33c192b736623ab573cf`. The v1.2.0 GitHub release does not publish a Windows Vulkan binary, so the installer clones that exact official tag, verifies its commit, and builds `llama-server` plus `llama-quantize` locally with Vulkan enabled. This requires Git, CMake, Visual Studio C++ Build Tools, Ninja, and the LunarG Vulkan SDK (`VULKAN_SDK`). The build is isolated under `%LOCALAPPDATA%\AMDLocalAI\llama.cpp\upstream\v1.2.0\vulkan`; the existing Unsloth runtime is not overwritten. It sets a 1,024-token minimum context and computes a `--fit-target` reserve to keep reported GPU allocations within a 7,168 MiB (7 GiB) budget. If Vulkan heap telemetry cannot be parsed, GPU offload is disabled rather than claiming the cap is enforced. CPU-only mode retains the conservative RAM-based context cap. `-Context` controls the CPU-mode context; `-MaxGpuUsageMiB` lowers the GPU budget when desired. **For Inkling-2-Mini, keep the `unsloth` runtime.** The selected Inkling GGUF uses Unsloth-specific model layout/metadata and the launcher intentionally blocks it on stock upstream rather than allowing a misleading Vulkan crash. The Unsloth runtime continues to use the matching Inkling DFlash2 sidecar, private draft quantization, and 32-byte tensor-alignment override. Test the official upstream channel first with Nemotron or another standard upstream-compatible GGUF; test Qwen3-VL only after confirming its multimodal projector is selected.

Or select a model explicitly:

~~~powershell
.\run-ai.ps1 "D:\Models\model.gguf"
~~~

The launcher prefers its private runtime and local build folders. It never searches the global PATH for `llama-server.exe`, so it will not accidentally use another application's runtime. The private runtime stays outside the project and is reused when you extract newer project versions. Pass `-ServerPath` only to explicitly override it. Advanced options:

~~~powershell
.\run-ai.ps1 "D:\Models\model.gguf" -Context 4096 -GpuLayers auto
~~~

Use `-GpuLayers 0` or `-CpuOnly` for a CPU-only control run. The API binds to 127.0.0.1 by default, uses the local API key local-engine, and offers terminal chat in the same PowerShell window. The terminal displays the selected GGUF model name, API model ID, and the actual context reported by llama.cpp after memory fitting. Inkling-2-Mini uses a conservative 128-token micro-batch to avoid Vulkan compute failures on constrained GPUs. GPU mode retains a 40,960-token minimum context target by default; this is intentional for long coding sessions, not a context-compression substitute. The launcher keeps Flash Attention enabled when the runtime advertises it and defaults to F16 for both target KV cache tensors as a conservative Vulkan compatibility baseline. Q4_0 and other KV formats remain opt-in through `-KvCacheType`; compare them only after a stable F16 run. For Inkling-2-Mini, it searches for the matching DFlash2 sidecar, quantizes a BF16 copy to Q4_K_M once, and caches it privately before enabling `draft-dflash2`. It no longer auto-selects the older DSpark draft. This requires `llama-quantize.exe` in the private runtime package; if that tool is absent, launch stops with an actionable error rather than silently using the oversized BF16 draft. The API server is tied to the launcher terminal: closing the terminal window, pressing Ctrl+C, or typing /exit stops it. Each new launch first stops stale llama-server processes owned by this project, including servers left behind by an earlier run. It does not terminate LM Studio or unrelated llama.cpp processes. If another application is using the selected API port, the launcher reports the conflict instead of reusing that server. Configure Hermes and other OpenAI-compatible clients with .\scripts\setup-clients.ps1. See [OpenAI-compatible API and client setup](docs/openai-compatible-api.md).

## Automatic speculative selection

~~~powershell
.\scripts\amd-local-launch.ps1 "D:\Models\model.gguf" -ServerPath ".\build-x64-windows-vulkan-release\bin\llama-server.exe" -GpuLayers auto -SpecType auto
~~~

The selector benchmarks:
1. Normal generation (baseline).
2. MTP, if the target model contains compatible MTP heads.
3. ngram-mod.
4. ngram-simple.
5. Any external draft models explicitly configured in the candidate manifest.

Each candidate runs in a separate server process with the same target model and launch settings. The selector waits for server health, sends repeated fixed-prompt completion requests, reads decode throughput from server timing fields, compares median tokens/second, stops trial processes, and starts the fastest successful configuration. The baseline is included so speculation is only selected if it wins the benchmark.

### External draft candidates

Copy the example manifest and edit its paths:

~~~powershell
Copy-Item .\scripts\speculative-candidates.example.json .\scripts\speculative-candidates.json
notepad .\scripts\speculative-candidates.json
~~~

Supported external types: draft-simple, draft-eagle3, draft-dflash, draft-dflash2, draft-dspark, and draft-lilicorr. Each requires a compatible draft GGUF converted for the exact target model/backbone. Drafts are not downloaded automatically and compatibility is not inferred from filenames.

### Memory limits

- Target-model preflight retains its 2.5 GiB available-RAM floor. Vulkan context and layer placement are auto-fitted at startup using the 7 GiB allocation budget; CPU-only mode retains the RAM-based context reduction.
- Before loading a separate draft, the selector requires the target and draft file sizes plus a 3 GiB free-RAM reserve. This is a screening heuristic, not an exact resident-memory estimate.
- llama.cpp memory fitting remains enabled for every candidate.
- Windows Vulkan drivers do not expose consistent per-process free-VRAM telemetry. Startup and benchmark failures are rejected, but no software layer can guarantee that a driver will never reset.

## Manual speculative mode

~~~powershell
# MTP-capable target only
.\scripts\amd-local-launch.ps1 "D:\Models\mtp-model.gguf" -SpecType draft-mtp

# Compatible separate draft
.\scripts\amd-local-launch.ps1 "D:\Models\target.gguf" -SpecType draft-simple -SpecDraftModel "D:\Models\compatible-draft.gguf"
~~~

See [speculative decoding](docs/speculative.md) for method requirements.

## Benchmarking

Keep model, quantization, context, prompt, output length, GPU layers, and background workload identical. Compare decode tokens/second separately from prompt-processing speed. Repeat tests after changing the model, context, GPU, or server build.

## Documentation

- [Windows Vulkan and automatic speculative selection](docs/windows-egpu-performance.md)
- [OpenAI-compatible API and client setup](docs/openai-compatible-api.md)
- [Speculative decoding methods](docs/speculative.md)
- [Adaptive runtime and model discovery](docs/strata-inspired-runtime.md)
- [Intel Mac performance notes](docs/intel-mac-performance.md)
- [Build instructions](docs/build.md)
- [Upstream llama.cpp documentation](https://github.com/ggml-org/llama.cpp/tree/master/docs)

## License

This repository retains the upstream llama.cpp licensing and notices. See LICENSE and upstream third-party notices.
