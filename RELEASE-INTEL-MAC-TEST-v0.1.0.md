# Intel Mac test release — v0.1.0

Status: **experimental test build**. This branch is intended for source review and staged testing by Codex on an Intel Mac. It is not a signed macOS application or a verified hardware release.

## Included

- llama.cpp-based local model launcher for macOS/Linux.
- Python RAM preflight and live RAM supervisor.
- Local context-compaction gateway on 127.0.0.1:9932.
- Existing Windows launcher and experimental Antigravity CLI adapter remain in the repository, but are not part of the Intel Mac test path.
- Cross-platform safety CI passed on Ubuntu, Windows, and macOS for the source revision used to create this release branch.

## Intel Mac test target

The initial target is an Intel MacBook Pro (mid-2015 class) with 16 GB system RAM. Detect the actual CPU, GPU, macOS version, and available memory at test time; do not assume a discrete GPU is usable. The default test should use CPU inference unless the installed llama.cpp build explicitly reports a compatible backend/device.

## Safety rules

1. Do not download or load a large model as the first test.
2. Do not set `LOCAL_AI_ALLOW_LOW_MEMORY=1`.
3. Do not lower the RAM stop thresholds to force a model to load.
4. Do not expose ports 9931 or 9932 beyond loopback.
5. Stop if the Mac becomes unusually hot, unresponsive, or begins heavy swapping.
6. The RAM guard does not protect against every GPU/driver fault, thermal event, kernel hang, or sudden allocation spike.
7. Do not claim a model is supported until a real load, health check, short generation, shutdown, and memory observation have passed on this machine.

## Staged test sequence

Run from the repository root in Terminal.

### 1. Inspect the machine and prerequisites

```bash
sw_vers
uname -a
sysctl -n machdep.cpu.brand_string
sysctl -n hw.memsize
python3 --version
```

Check whether the local llama.cpp server exists:

```bash
test -x ./build/bin/llama-server && ./build/bin/llama-server --version
```

If it is not present, do not improvise a binary. Follow the repository's llama.cpp build instructions and build the server for this Intel Mac. Record the exact build options and whether Metal is actually available.

### 2. Run non-inference checks

```bash
python3 -m py_compile scripts/preflight-model.py scripts/discover-local-models.py scripts/runtime-guard.py scripts/context-gateway.py
python3 -m unittest discover -s scripts/tests -v
bash -n scripts/amd-local-launch.sh
./scripts/amd-local-launch.sh --help
```

These checks do not load a model.

### 3. Check local model discovery

```bash
python3 scripts/discover-local-models.py --format gguf --json
```

Do not select a large model yet. Record the available model paths and file sizes without copying or moving model files.

### 4. Select a small test model

Use a small, already-downloaded GGUF model suitable for CPU testing. Confirm its license and source. Run the launcher with an explicit model path:

```bash
./scripts/amd-local-launch.sh "/absolute/path/to/small-test-model.gguf"
```

The launcher performs a RAM preflight, enumerates llama.cpp devices, then starts the guarded server. The default guard thresholds are 3072 MiB available during loading and 2048 MiB while running. Do not bypass a preflight block.

### 5. Verify the local API

In a second Terminal window:

```bash
curl --fail http://127.0.0.1:9931/health
curl --fail http://127.0.0.1:9931/v1/models
```

Use the protected gateway for client requests:

```bash
curl --fail http://127.0.0.1:9932/v1/models
```

Only after health and model listing work, send one short text-only completion request to port 9932. Keep the requested output short. Then stop the launcher with Ctrl+C and verify both ports close.

### 6. Record results

Report:
- Mac model identifier, CPU, macOS version, total RAM.
- llama-server version/build options and device list.
- Model name, quantization, file size, and context size.
- Available RAM before launch, during load, and after readiness.
- Whether the API health check, short generation, and clean shutdown passed.
- Any swap growth, stalls, crashes, or thermal concerns.
- Full terminal output from failed steps, with personal paths/usernames redacted.

## Known limitations

- RAM monitoring is not VRAM monitoring and is not a hardware-level crash barrier.
- Model compatibility and Metal acceleration depend on the exact llama.cpp build and Intel Mac GPU/OS combination.
- Context compaction summarizes older turns; it is not lossless.
- Multimodal requests and unusual tool schemas require separate validation.
- Antigravity CLI adapter compatibility is experimental and is not part of this macOS smoke-test sequence.

## Codex handoff prompt

> Review this repository branch as a cautious macOS/Intel test engineer. Do not use GitHub Copilot. Do not merge to main, rewrite history, or change release files without explaining the proposed diff. First inspect the launcher, preflight, runtime guard, context gateway, and tests. Run only the non-inference checks in Stage 2. Identify macOS-specific bugs, especially RAM telemetry parsing, process-group shutdown, signal handling, and llama.cpp build/device assumptions. Fix only reproducible issues and add tests. Then report the exact commands and results. Do not start inference or load a model until I explicitly approve the staged small-model test. Never set LOCAL_AI_ALLOW_LOW_MEMORY=1 or weaken the safety thresholds.
