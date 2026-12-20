# Intel Mac performance and Metal GPU offload

This guide targets the Intel MacBook Pro test machine. It keeps the existing
CPU build and safety launcher intact while adding an isolated Release + Metal
build for comparison.

## 1. Build a separate Metal-enabled server

From the repository root on macOS:

```bash
chmod +x scripts/apple/build-metal.sh
./scripts/apple/build-metal.sh
```

The helper writes to `build-metal/`, not `build/`, and limits compilation to
two jobs by default to avoid unnecessary memory pressure. To use a different
compile limit, set `LLAMA_BUILD_JOBS` to a positive integer. Building does not
load a model or start inference.

A successful build does not prove that the old Radeon GPU can execute the
current Metal kernels. The final `--list-devices` output is the first check.
If it lists only CPU, this build cannot offload to Metal on that system.

## 2. Launch with automatic offload

```bash
LLAMA_SERVER="$PWD/build-metal/bin/llama-server" \
LLAMA_GPU_LAYERS=auto \
./scripts/amd-local-launch.sh "/absolute/path/to/model.gguf"
```

GPU offload is opt-in: set `LLAMA_GPU_LAYERS=auto`. The launcher then
requests up to 99 GPU layers only when `--list-devices` reports a Metal,
Vulkan, ROCm, CUDA, SYCL, or OpenCL device. Without this variable, the existing
CPU-only launch behavior is preserved. Existing `--fit on` and
the configured fit margin remain active, so llama.cpp can reduce offload to
fit the detected device memory. This is a request, not proof that all layers
were offloaded; check the server startup log for the actual offloaded-layer
count and backend.

To disable offload without changing the build:

```bash
LLAMA_SERVER="$PWD/build-metal/bin/llama-server" \
LLAMA_GPU_LAYERS=0 \
./scripts/amd-local-launch.sh "/absolute/path/to/model.gguf"
```

To request a specific layer count, set `LLAMA_GPU_LAYERS` to a non-negative
integer. The default is `0` to preserve the existing CPU-only behavior. Use `auto` to
opt in to device-detected offload.

## 3. Compare fairly

Use the same GGUF, prompt, context, and generation length for CPU and Metal
runs. Record the generation tokens/second from the server log, prompt
processing speed, actual offloaded layer count, peak memory, and whether the
system swaps. Run each test more than once after the first warm-up.

Do not assume Metal is faster on a 2015 AMD GPU: old GPU architecture,
driver support, transfer overhead, and memory capacity can make partial
offload slower than CPU inference. If Metal fails to initialize, crashes, or
is slower, set `LLAMA_GPU_LAYERS=0` and use the existing CPU path.

## 4. Safe tuning order

1. Confirm the Release build and backend first.
2. Compare CPU-only and automatic GPU offload.
3. If CPU-only is faster, test `--threads` values through the launcher's
   extra arguments, one change at a time; do not assume all logical threads
   are optimal.
4. Keep the default context, batch, micro-batch, fit margin, and RAM preflight
   unchanged until measurements show a safe reason to adjust them.

This is an experimental performance path, not a verified speedup. No model
files are changed, and the existing build directory is not overwritten.
