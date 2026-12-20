# AMD Local AI Engine

A Windows-first local inference launcher using **only the official upstream [ggml-org/llama.cpp](https://github.com/ggml-org/llama.cpp) stable v1.2.0 runtime**, built with Vulkan enabled. The previous Unsloth fork is no longer a runtime option in this project.

The project keeps its PowerShell launcher, Python model discovery and RAM preflight, local OpenAI-compatible API, Vulkan device diagnostics, memory fitting, optional speculative decoding, and Rust reliability checks. Rust is not part of model inference.

> Experimental hardware note: a Vulkan build does not guarantee that every model or GPU kernel is stable on every driver. The launcher cannot guarantee protection from a GPU driver reset or hardware fault.

## Runtime policy

- Runtime: official upstream llama.cpp **v1.2.0**, pinned to commit `7b923e60af99239b876f33c192b736623ab573cf`.
- Backend: Vulkan only. The installer refuses to silently substitute a CPU build or a different runtime.
- The v1.2.0 GitHub release does not publish a Windows Vulkan binary, so the installer builds the exact official tag from source.
- The installer verifies the checked-out commit and checks that the resulting server enumerates Vulkan before installing.
- Runtime location: `%LOCALAPPDATA%\AMDLocalAI\llama.cpp\upstream\v1.2.0\vulkan\`.
- The previous Unsloth runtime may remain in the user's cache, but the launcher no longer selects or installs it.
- Inkling GGUFs using the Unsloth-specific looped-layer layout are not compatible with stock upstream. The launcher blocks these files before GPU initialization. Use a mainline-compatible GGUF; the existing Unsloth-specific Inkling DFlash2 workflow is not supported by this runtime.

## Windows 11 requirements

- Windows 11 and PowerShell 5.1 or newer.
- Python 3.
- Git and CMake.
- Visual Studio 2022 or newer with Desktop development with C++ / x64 MSVC tools.
- Ninja (or the Ninja component installed with Visual Studio CMake tools).
- LunarG Vulkan SDK with `VULKAN_SDK` set.
- An AMD Vulkan driver compatible with the GPU.

The first launch builds the pinned official runtime. This can take several minutes and requires an internet connection and the listed build tools. It does not modify LM Studio or Hugging Face model files.

## Launch

From the project directory:

```powershell
.\run-ai.ps1
```

The launcher discovers local GGUF models and displays a paged model picker. It starts the official upstream server on `127.0.0.1:9931` by default.

To select a model directly:

```powershell
.\run-ai.ps1 "D:\Models\model.gguf"
```

Useful options:

```powershell
.\run-ai.ps1 -Context 40960
.\run-ai.ps1 -Context 8192 -BatchSizeOverride 128 -UbatchSizeOverride 64
.\run-ai.ps1 -CpuOnly
.\run-ai.ps1 -GpuLayers 0
```

The normal context target remains 40,960 tokens. Flash Attention is enabled when advertised by the runtime. K and V KV cache default to f16. The GPU budget defaults to 7,168 MiB. The launcher checks the device list and memory telemetry before enabling Vulkan offload; if it cannot enforce the configured GPU budget, it falls back to CPU rather than claiming the limit is protected.

The launcher probes the exact server's help output before adding optional flags. Unsupported fork-only options are not assumed to exist. Model-specific batch overrides remain available for controlled diagnostics.

## API and clients

- Base URL: `http://127.0.0.1:9931/v1`
- Models: `GET /v1/models`
- Chat: `POST /v1/chat/completions`
- Metrics: `GET /metrics` (when enabled)
- Default local API key: `local-engine`

Configure supported OpenAI-compatible clients:

```powershell
.\scripts\setup-clients.ps1
```

Hermes can use the OpenAI-compatible endpoint. Google Antigravity CLI uses Gemini-compatible requests and cannot connect directly to this OpenAI chat-completions endpoint without a compatible adapter.

## Speculative decoding

The launcher retains explicit speculative decoding options where the official runtime advertises support. A draft model must be compatible with the target model; compatibility is not inferred from filenames. Fork-specific draft formats and extensions are not guaranteed to work on upstream.

Inkling-2-Mini's Unsloth-format target and its DFlash2 sidecar are intentionally not enabled with this stock upstream runtime. This is a model-format limitation, not a reason to silently fall back to a second runtime.

## Rust reliability checks

Rust is used only for standalone reliability-policy tests and CI checks. It does not replace llama.cpp, participate in inference, or need to be installed for normal model serving.

Run the tests from the repository root:

```powershell
cargo fmt --manifest-path checks/rust/Cargo.toml -- --check
cargo test --manifest-path checks/rust/Cargo.toml
cargo clippy --manifest-path checks/rust/Cargo.toml --all-targets -- -D warnings
```

## Validation status

The official source pin and installer logic are repository changes. A successful compile, runtime launch, model load, API response, or WX 8200 benchmark must be confirmed on the target Windows machine; none is claimed by this README until those tests have actually run.

## Documentation

- [OpenAI-compatible API and client setup](docs/openai-compatible-api.md)
- [Windows Vulkan and eGPU performance](docs/windows-egpu-performance.md)
- [Speculative decoding](docs/speculative.md)
- [Adaptive runtime and model discovery](docs/strata-inspired-runtime.md)
- [Build instructions](docs/build.md)
- [Upstream llama.cpp documentation](https://github.com/ggml-org/llama.cpp/tree/master/docs)

## License

This project retains its own license and the applicable upstream llama.cpp licensing and notices. See LICENSE and upstream third-party notices.
