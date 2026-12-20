# Windows GPU performance path

The Windows machine is the primary performance target. The Intel Mac test is
only a way to validate ideas; its speed is not used as a proxy for Windows.

## Hardware/backend reality

The Radeon Pro WX 8200 is a Vega-generation GPU with 8 GiB HBM2. This path
uses llama.cpp's Vulkan backend because it is a practical cross-vendor Windows
backend. The installed AMD driver and Vulkan runtime must expose the card.
Do not assume ROCm is supported by the current Windows installation.

## 1. Build a separate Release + Vulkan server

Install:
- Visual Studio 2022 Build Tools with the Desktop development with C++ workload.
- CMake.
- Ninja.
- A current AMD graphics driver and Vulkan runtime for the WX 8200.

From the repository root in PowerShell:

    .\scripts\windows\build-vulkan.ps1

The script creates a separate \`build-vulkan\` directory and does not overwrite
the existing \`build\` output. It builds only the Release \`llama-server\`
target. The final \`--list-devices\` output must show a Vulkan device before
GPU offload can be tested. If it lists CPU only, stop here and resolve the
Vulkan driver/build setup rather than assuming acceleration is active.

## 2. Run an explicit GPU-offload test

    .\scripts\amd-local-launch.ps1 -ServerPath ".\build-vulkan\bin\llama-server.exe" -GpuLayers auto -Model "D:\Models\model.gguf"

The launcher requests up to 99 GPU layers only when the server reports a
Vulkan device. Existing automatic memory fitting and the 1 GiB fit margin
remain enabled. Inspect the startup log for the actual number of offloaded
layers. Detection alone is not proof that layers were offloaded or that
generation became faster.

To run the CPU baseline with the exact same server binary:

    .\scripts\amd-local-launch.ps1 -ServerPath ".\build-vulkan\bin\llama-server.exe" -GpuLayers 0 -Model "D:\Models\model.gguf"

## 3. Benchmark in a controlled way

Use the same model file, prompt, context length, output-token limit, and
background workload for each run. Record:
- Generation tokens/second (not prompt-processing tokens/second).
- Prompt-processing tokens/second.
- Actual GPU-offloaded layer count from the startup log.
- GPU utilization, dedicated GPU memory, shared GPU memory, and system RAM.
- Whether the eGPU link or CPU becomes saturated.

Run at least three comparable generations per configuration and compare the
median. Ignore the first warm-up result if model loading or shader compilation
makes it atypical. Do not change CPU share, batch sizes, context, and offload
count simultaneously.

## 4. MoE tuning comes after a working GPU baseline

The repository already has a custom expert cache. Only after confirming that
Vulkan inference is stable should you compare \`LLAMA_MOE_CACHE_CPU_SHARE\`
values such as 0, 0.10, and 0.20. A CPU share can overlap cache misses but can
also steal CPU time from inference and reduce speed. Keep the best measured
value, not the largest value.

Do not increase the fit target or disable the memory preflight just to force
more layers onto the eGPU. If Vulkan crashes, fails to load, or is slower,
return to \`-GpuLayers 0\` and preserve the existing working configuration.

## Status

This is an experimental path. The build helper and launcher changes have not
been verified on the user's Windows hardware yet. No performance gain is
claimed until measured there.
