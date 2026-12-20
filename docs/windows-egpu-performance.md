# Windows AMD inference and automatic speculative selection

This is the primary runtime path for Windows 11. The scripts support AMD Vulkan devices, including external Radeon GPUs, but the actual llama-server device list must be checked rather than assuming the eGPU is active.

## Build and verify Vulkan

Run in a Visual Studio 2022 Developer PowerShell with CMake and the Vulkan SDK:

~~~powershell
cmake --preset x64-windows-vulkan-release
cmake --build build-x64-windows-vulkan-release --config Release --target llama-server
.\build-x64-windows-vulkan-release\bin\llama-server.exe --list-devices
~~~

Confirm the intended Radeon device appears. If it does not, resolve the driver, Vulkan SDK, and eGPU connection before benchmarking.

## Normal launch

~~~powershell
.\scripts\amd-local-launch.ps1 "D:\Models\model.gguf" -ServerPath ".\build-x64-windows-vulkan-release\bin\llama-server.exe" -GpuLayers auto
~~~

For a CPU-only control, use `-GpuLayers 0` or `-CpuOnly`.

## Test the isolated upstream Vulkan runtime

The default launcher uses the pinned Unsloth runtime. To compare against the official upstream llama.cpp Windows Vulkan build without replacing that runtime, run:

~~~powershell
.\run-ai.ps1 -RuntimeChannel upstream
~~~

On first use, the launcher downloads upstream `b13526` into a separate `%LOCALAPPDATA%\\AMDLocalAI\\llama.cpp\\upstream\\` folder and verifies the published SHA-256 before extraction. It then opens the usual model picker. This is a diagnostic build, not a guarantee of compatibility or a new default. If it fails, the default Unsloth runtime and `-CpuOnly` fallback remain available.


### Inkling-2-Mini Vulkan prefill profile

The launcher detects Inkling-2-Mini and now uses batch 512 / micro-batch 512. The earlier batch 128 / micro-batch 28 workaround avoided the oversized looped-graph compute allocation reported in llama.cpp issue #32910, but sharply limited prompt throughput. Upstream scheduler fix #33256 was merged on December 9, 2026 and is included in the project's pinned upstream b13526 runtime (and later Unsloth b13171 runtime). The old ubatch=28 workaround is therefore removed. llama.cpp memory fitting remains enabled and still applies the configured 7 GiB GPU budget. If startup fails or Windows reports memory pressure, use the conservative fallback: \`-ExtraArgs @("--ubatch-size","256","--batch-size","256")\`.

## Automatic speculative selection

~~~powershell
.\scripts\amd-local-launch.ps1 "D:\Models\model.gguf" -ServerPath ".\build-x64-windows-vulkan-release\bin\llama-server.exe" -GpuLayers auto -SpecType auto
~~~

The selector compares a normal baseline, MTP, ngram-mod, and ngram-simple. It then tests optional external draft models listed in scripts/speculative-candidates.json.

For each candidate it:
1. Checks available RAM. A separate draft is skipped unless its file size plus a 3 GiB reserve fits in current free RAM.
2. Starts a separate server process using the same target model, context, GPU layer request, and fitting settings.
3. Waits for the local /health endpoint.
4. Sends repeated deterministic /completion requests and reads decode throughput from response timing fields.
5. Stops the trial server, compares median decode tokens/second, and starts the fastest successful candidate.

The baseline ensures speculation is only selected when it beats normal generation in this screening benchmark. MTP only works when the target checkpoint contains compatible MTP heads. DFlash, DFlash2, DSpark, EAGLE-3, LiliCorr, and draft-simple require compatible draft artifacts. They are not interchangeable and cannot be safely selected from filenames alone.

## Optional candidate manifest

Copy scripts/speculative-candidates.example.json to scripts/speculative-candidates.json and edit the paths:

~~~json
{
  "version": 1,
  "candidates": [
    {
      "type": "draft-dflash",
      "draft_model": "D:\\Models\\compatible-dflash-draft.gguf",
      "n_max": 3
    },
    {
      "type": "draft-dspark",
      "draft_model": "D:\\Models\\compatible-dspark-draft.gguf",
      "n_max": 3
    }
  ]
}
~~~

Only list artifacts converted for the exact target model/backbone. No files are downloaded automatically.

## Benchmark and safeguards

The default benchmark uses three measured runs of 48 generated tokens with a fixed prompt, seed, and greedy sampling. The median valid decode rate is used. This is a screening benchmark; representative workloads can rank methods differently.

The target-model preflight retains the existing 2.5 GiB available-RAM floor and context reduction for CPU mode. Vulkan mode leaves context size and GPU layer placement unset so llama.cpp fitting can choose the largest context and layer placement within the configured VRAM margin. The launcher derives the fit margin from the reported Vulkan heap to cap estimated allocation at 7 GiB. Before loading a separate draft, the selector checks target and draft file sizes plus a 3 GiB free-RAM reserve. This is a screening heuristic, not a complete estimate of model, KV cache, or runtime memory. llama.cpp memory fitting remains enabled for every candidate.

Windows Vulkan does not provide consistent per-process free-VRAM telemetry across AMD driver versions. Failed initialization or benchmarking rejects a candidate, but the selector cannot guarantee protection from every driver reset, allocation spike, or hardware fault. Trial logs are retained in a temporary directory printed by the selector.

## Rollback

Use the default -SpecType none and, if needed, -GpuLayers 0 to return to non-speculative CPU inference. Keep a known-good server build available. Remove candidates from the manifest if they repeatedly fail and retain their logs for diagnosis.
