# Windows performance path: Legion Go + Radeon Pro WX 8200 eGPU

This is the primary performance path for the Windows 11 machine. The target
hardware currently documented for this setup is a Ryzen Z1 Extreme system and
an external Radeon Pro WX 8200 with 8 GiB HBM2, connected over USB4. The
external link can constrain workloads that frequently move tensors between
system memory and the GPU.

## 1. Build a separate Vulkan Release server

Use a Visual Studio 2022 Developer PowerShell with CMake and the Vulkan SDK
installed. From the repository root:

```powershell
cmake --preset x64-windows-vulkan-release
cmake --build build-x64-windows-vulkan-release --config Release --target llama-server
```

This uses the existing `x64-windows-vulkan-release` preset and writes to a
separate build directory. It does not overwrite the existing `build` output.

Check which devices the binary can actually use:

```powershell
.\build-x64-windows-vulkan-release\bin\llama-server.exe --list-devices
```

The Vulkan list is authoritative. Confirm that the Radeon Pro WX 8200 appears.
If it lists only the integrated Radeon GPU or CPU, do not assume the eGPU is
being used. Check the Vulkan SDK, AMD driver, eGPU connection, and device list
before benchmarking.

## 2. Launch with automatic Vulkan offload

```powershell
.\scripts\amd-local-launch.ps1 "D:\Models\your-model.gguf" -ServerPath ".\build-x64-windows-vulkan-release\bin\llama-server.exe" -GpuLayers auto
```

The Windows launcher detects a Vulkan device and requests up to 99 GPU layers.
The existing `--fit on` memory fitting remains enabled, with the configured
fit margin. Check the startup log for the actual offloaded-layer count and
which Vulkan device was selected. Device enumeration alone does not prove the
WX 8200 is doing the inference work.

For a CPU-only control run:

```powershell
.\scripts\amd-local-launch.ps1 "D:\Models\your-model.gguf" -ServerPath ".\build-x64-windows-vulkan-release\bin\llama-server.exe" -GpuLayers 0
```

The default is `auto` on this experimental Windows branch. Use `-GpuLayers 0`
to disable offload. A numeric value requests a specific maximum layer count.

## 3. Benchmark without changing multiple variables

For CPU and Vulkan runs, keep the same GGUF, prompt, context size, generation
length, and background workload. Record:

- Decode/generation tokens per second (not prompt-processing tokens/second).
- Prompt-processing tokens per second separately.
- Actual GPU-offloaded layer count and selected Vulkan device.
- Peak system RAM, GPU memory use, and whether Windows starts paging.
- GPU utilization and CPU utilization during generation.

Run at least three trials after a warm-up and compare the median. Use the same
short prompt and a fixed generation length. Do not compare one cold start with
one warmed-up run.

## 4. MoE cache tuning comes after backend verification

The existing engine already has an adaptive MoE expert cache. On an eGPU,
cache misses and transfers across the USB4 link can dominate. Only after
confirming the WX 8200 is selected, compare the default CPU miss share with
small values such as `0.10` and `0.15`:

```powershell
$env:LLAMA_MOE_CACHE_CPU_SHARE = "0.10"
.\scripts\amd-local-launch.ps1 "D:\Models\your-model.gguf" -ServerPath ".\build-x64-windows-vulkan-release\bin\llama-server.exe" -GpuLayers auto
```

Unset the override to return to the default:

```powershell
Remove-Item Env:LLAMA_MOE_CACHE_CPU_SHARE -ErrorAction SilentlyContinue
```

These values are experiments, not guaranteed improvements. CPU-side expert
work can compete with token sampling and other CPU work, so keep a setting
only if repeated decode measurements improve without increasing paging or
instability.

## 5. MTP and speculative decoding

The server build in this repository documents `draft-mtp` support. MTP uses
prediction heads attached to the target model itself; it does not use a
separate small draft GGUF. It only works when the target architecture and
checkpoint actually contain compatible MTP heads. A normal Qwen 7B GGUF
without those heads cannot gain MTP by setting a flag.

For a compatible MTP checkpoint, try:

```powershell
.\scripts\amd-local-launch.ps1 "D:\Models\mtp-capable-model.gguf" -ServerPath ".\build-x64-windows-vulkan-release\bin\llama-server.exe" -GpuLayers auto -SpecType draft-mtp -SpecDraftNMax 3
```

Start with 3 draft tokens. Then compare 2, 3, 4 and 6 using the same prompt
and generation length. Keep the value that improves median decode speed
without excessive VRAM use or instability. MTP is opt-in; the normal launch
path remains non-speculative.

For ordinary models that do not have MTP heads, a compatible separate draft
model can be tested with `-SpecType draft-simple -SpecDraftModel
"D:\Models\small-draft.gguf"`. The draft should be compatible with the
target tokenizer and architecture. An unsuitable draft can make inference
slower, consume more memory, or fail to load. The launcher does not silently
download a draft model or substitute an incompatible one.

Other documented modes include EAGLE-3, DFlash/DSpark and n-gram speculation.
They require their corresponding compatible draft artifacts or workloads;
they are not universal speed switches. See [speculative decoding](speculative.md)
for supported modes and model conversion requirements.

## Safety and rollback

Do not reduce the RAM preflight floor or fit margin to force a larger model
onto the eGPU. Keep the original CPU build available. If Vulkan initialization
fails, the device is not listed, the server crashes, or decode speed is worse,
run with `-GpuLayers 0` and use the CPU path while collecting logs.

A Vulkan-enabled build is not itself proof of acceleration. Verify the
selected device and actual layer offload in the server startup output.
