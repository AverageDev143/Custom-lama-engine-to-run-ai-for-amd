# Windows AMD inference and eGPU performance

This project uses one inference runtime: the official upstream llama.cpp v1.2.0 stable source tag, built for Windows x64 with Vulkan enabled. The launcher does not switch between the Unsloth fork and upstream builds.

## Install and verify the official runtime

The first launch builds the pinned upstream source commit with the Vulkan backend. Required tools are Git, CMake, Visual Studio C++ Build Tools, Ninja, and the LunarG Vulkan SDK. The installer verifies the source commit and checks `llama-server.exe --list-devices` before installing the runtime under `%LOCALAPPDATA%\AMDLocalAI\llama.cpp\upstream\v1.2.0\vulkan\`.

From the repository root:

```powershell
.\run-ai.ps1
```

The model picker starts after the runtime is installed. The launcher uses the exact private v1.2.0 binary; it does not select a stale local build or a globally installed llama.cpp executable. You can verify the runtime and GPU with:

```powershell
& "$env:LOCALAPPDATA\AMDLocalAI\llama.cpp\upstream\v1.2.0\vulkan\llama-server.exe" --version
& "$env:LOCALAPPDATA\AMDLocalAI\llama.cpp\upstream\v1.2.0\vulkan\llama-server.exe" --list-devices
```

Confirm that `Vulkan0: Radeon (TM) PRO WX 8200` appears before benchmarking. Device enumeration confirms backend availability, not stability or performance for every model.

## Runtime settings

The default context target is 40,960 tokens, Flash Attention is enabled when supported, and K/V cache precision defaults to f16. The launcher derives its fitting reserve from Vulkan heap telemetry and uses a 7,168 MiB GPU budget by default. It keeps one parallel slot. The batch profile defaults to 512/256, with an Inkling filename profile of 128/64; batch overrides are available for controlled tests.

Example diagnostic launch:

```powershell
.\run-ai.ps1 -Context 8192 -BatchSizeOverride 128 -UbatchSizeOverride 64
```

A Vulkan API or model initialization failure should be investigated from the saved server stderr and device-enumeration logs. Do not interpret a failed model load as proof that every upstream model or every Vulkan device is broken.

## Model compatibility

Stock upstream llama.cpp supports its registered model architectures and GGUF formats. It does not automatically support fork-specific model layouts or metadata. The existing Inkling-2-Mini GGUF uses an Unsloth-specific layout and is deliberately blocked before server startup; a mainline-compatible Inkling GGUF is required. Its Unsloth-specific DFlash2 workflow is not part of this upstream-only runtime.

External speculative draft types are available only when the pinned upstream build advertises the required flags and the draft is compatible with the exact target model. DFlash, DFlash2, DSpark, EAGLE-3, LiliCorr, and simple draft models are not interchangeable. No draft is selected solely from its filename.

## Performance test order

Keep the model, quantization, context, batch, prompt, and background workload identical when comparing builds. Measure prompt-processing speed separately from generation speed.

1. Start with Nemotron 4B as the known-working baseline.
2. Test a standard upstream-compatible text model.
3. Test Qwen3-VL only with its required compatible multimodal projector configured and verified.
4. Treat Inkling as unsupported until a mainline-compatible target GGUF is available.

A successful server startup does not establish that the target model loaded correctly. Confirm `/v1/models`, send a short chat completion, and record prefill and decode rates.

## Safeguards and limits

The preflight checks available system RAM and warns before loading a model much larger than currently available memory. Vulkan memory telemetry can include driver-managed shared memory and does not guarantee an exact per-process VRAM cap. The launcher refuses GPU offload when it cannot read the device memory information needed for its budget calculation, but no software guard can prevent every driver reset, allocation spike, or hardware fault.

For a CPU control run:

```powershell
.\run-ai.ps1 -CpuOnly
```

CPU mode is a diagnostic fallback, not a replacement for the Vulkan performance path.
