# AMD Local AI Engine

A Windows-first local inference launcher using **only the official upstream [ggml-org/llama.cpp](https://github.com/ggml-org/llama.cpp) stable v1.2.0 runtime**, built with Vulkan enabled. The previous Unsloth fork is no longer a runtime option in this project.

The project keeps its PowerShell launcher, Python model discovery and RAM preflight, local OpenAI-compatible API, Vulkan device diagnostics, memory fitting, optional speculative decoding, and Rust reliability checks. Rust is not part of model inference.

> Experimental hardware note: a Vulkan build does not guarantee that every model or GPU kernel is stable on every driver. The launcher cannot guarantee protection from a GPU driver reset or hardware fault.

## Runtime policy

- Runtime: official upstream llama.cpp **v1.2.0**, pinned to commit `7b923e60af99239b876f33c192b736623ab573cf`.
- Backend: Vulkan only. The installer refuses to silently substitute a CPU build or a different runtime.
- The upstream release pipeline publishes a Windows x64 Vulkan archive for build tag `b13368`, whose signed Git tag resolves to the exact pinned v1.2.0 commit above.
- The installer downloads that upstream archive directly, verifies its SHA-256 checksum, checks that the server enumerates Vulkan, and installs it privately. No compiler, CMake, Ninja, Git, or Vulkan SDK installation is needed.
- Runtime location: `%LOCALAPPDATA%\AMDLocalAI\llama.cpp\upstream\v1.2.0\vulkan\`.
- The previous Unsloth runtime may remain in the user's cache, but the launcher no longer selects or installs it.
- Inkling-2-Mini is not rejected by filename. Current upstream supports the mainline `inkling2_loop` GGUF architecture; legacy GGUFs using the old `inkling2` layout may still fail and must be replaced with a current mainline-layout file. The launcher lets the runtime validate the actual file instead of incorrectly blocking every Inkling model.
- GPT-OSS models use an automatic CPU-MoE placement profile when the pinned server advertises `--cpu-moe`. This keeps expert tensors out of the WX 8200 while allowing other eligible layers to use Vulkan. Large GPT-OSS files can still create substantial system-RAM pressure, so the preflight warning remains.
- The upstream Inkling speculative sidecar is DSpark. The launcher only auto-selects a current `dspark-Inkling-2-Mini-Q8_0.gguf` or BF16 sidecar; it deliberately ignores legacy `*_Old.gguf` and Unsloth DFlash2 files.

## Windows 11 requirements

- Windows 11 and PowerShell 5.1 or newer.
- Python 3.
- An AMD Vulkan driver compatible with the GPU.
- Internet access on first launch.

The first launch downloads the pinned official upstream Vulkan binary, verifies its checksum, and installs it into the private AMDLocalAI directory. It does not install system-wide build tools or modify LM Studio or Hugging Face model files.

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

Inkling-2-Mini mainline GGUFs can run on this runtime when they use the supported `inkling2_loop` architecture. Old-layout GGUFs cannot be repaired by re-quantizing the already-quantized GGUF; obtain a current mainline-layout GGUF instead. For speculative decoding, use the current upstream DSpark GGUF sidecar, not the older Unsloth DFlash2 adapter.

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


## SQLite context memory (experimental)

The optional SQLite context proxy archives full chat history locally and
retrieves relevant older turns into a bounded live prompt. This can reduce KV
cache use so llama.cpp's Vulkan memory fitter may have room for more GPU layers.
It does not enlarge the model's native context window, and retrieved text still
uses prompt tokens.

For a 4K live-context test, run llama-server on port 9932, then start the proxy
in a second PowerShell terminal:

    .\scripts\start-context-memory.ps1 -Port 9931 -UpstreamPort 9932 -PromptBudget 3000

Point OpenAI-compatible clients at http://127.0.0.1:9931/v1. The SQLite archive
defaults to %LOCALAPPDATA%\AMDLocalAI\memory\context.db. Send a stable
X-Conversation-ID header to keep separate conversations isolated. Stop the
proxy with:

    .\scripts\start-context-memory.ps1 -Stop

See docs/sqlite-context-memory.md for architecture, memory pinning, database
inspection, and current limitations. This feature is experimental and does not
change the production runtime or saved model profile.


### Vulkan profiling switches

The launcher now accepts -VulkanPerfLogger and -VulkanMemoryLogger. For a
diagnostic run, use -VulkanPerfLogger -VulkanPerfFrequency 16; operation-level
timings are written to the server stderr log. This helps identify whether
MUL_MAT_ID expert matmuls, attention, quantized dense matmuls, or dispatch/fusion
overhead dominate before changing Vulkan kernels. Profiling is opt-in because
it adds logging overhead.
