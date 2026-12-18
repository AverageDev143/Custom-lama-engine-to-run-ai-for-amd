# Rust Runtime Migration — Experimental Design

Status: design-only scaffold. This document does not change the existing launcher or runtime behavior.

## Goals

- Reduce orchestration overhead without changing model inference behavior.
- Improve process supervision and fail-safe shutdown behavior.
- Preserve the existing llama.cpp server, GGUF model format, backend selection, API ports, and Antigravity compatibility.
- Keep the current Python implementation available as the reference/fallback until Rust parity is demonstrated.

## Non-goals

- Do not rewrite llama.cpp, GGML, GPU kernels, quantization, or model loading.
- Do not claim that Rust increases tokens/second. Inference throughput is primarily determined by the model, backend, hardware, and llama.cpp configuration.
- Do not change memory thresholds, context defaults, batch settings, GPU offload, or thread counts as part of the language migration.
- Do not remove or silently replace existing Python entry points.

## Proposed architecture

1. **Rust supervisor (first component):** launch the existing llama-server child process with the same arguments; capture stdout/stderr; monitor process exit and host available RAM; perform bounded graceful shutdown followed by forced termination if necessary. Fail closed if memory telemetry becomes unavailable.
2. **Compatibility layer:** preserve current command-line arguments, environment variables, health checks, ports, and exit codes. Keep the existing launcher usable.
3. **Rust context gateway (later, optional):** only consider after supervisor parity. Preserve the current OpenAI-compatible routes, token accounting, compaction behavior, and error semantics. Do not put inference work on the gateway hot path.
4. **Python retirement:** only after cross-platform tests and real hardware comparisons show equivalent behavior. Keep a rollback path.

## Migration gates

- Gate A: document current Python behavior and capture golden tests for arguments, environment, health checks, RAM thresholds, and shutdown.
- Gate B: Rust supervisor compiles on Windows, macOS, and Linux; unit tests cover telemetry failure, low-memory stop, child exit, and shutdown timeout.
- Gate C: integration tests use a dummy child process; no model is loaded.
- Gate D: compare old and new supervisor with the same small-model configuration on actual hardware. Record startup time, idle RAM, peak RAM, tokens/second, and shutdown behavior.
- Gate E: opt-in rollout only if generation speed is not materially worse and safety tests pass.

## Safety requirements

- Never run a model automatically during build or CI.
- Never lower the existing RAM safety thresholds to make a test pass.
- Keep service listeners bound to loopback unless a separate, explicit networking change is approved.
- Do not automatically restart a process that was stopped for memory pressure.
- On telemetry failure, stop the managed server rather than assuming memory is safe.
- Treat RAM monitoring as one safeguard, not a guarantee against GPU driver resets, VRAM exhaustion, thermal faults, kernel hangs, or sudden allocation spikes.

## Validation and rollback

The Python launcher remains the default until all gates pass. The Rust supervisor must be opt-in during testing. A failed test must leave the Python path untouched. No release or production-support claim is made by this design document.
