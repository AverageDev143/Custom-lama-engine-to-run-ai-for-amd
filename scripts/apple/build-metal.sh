#!/usr/bin/env bash
# Build a separate optimized llama-server with the macOS Metal backend.
# This never overwrites the existing ./build directory or runs a model.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD_DIR="${ROOT}/build-metal"
JOBS="${LLAMA_BUILD_JOBS:-2}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "This build helper is for macOS only." >&2
  exit 2
fi
if ! command -v cmake >/dev/null 2>&1; then
  echo "CMake is required. Install it and the Xcode Command Line Tools first." >&2
  exit 1
fi
if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
  echo "LLAMA_BUILD_JOBS must be a positive integer." >&2
  exit 2
fi

echo "Configuring a separate Release build with GGML_METAL=ON."
echo "Build directory: $BUILD_DIR"
echo "Parallel compile jobs: $JOBS"
cmake -S "$ROOT" -B "$BUILD_DIR" \
  -DCMAKE_BUILD_TYPE=Release \
  -DGGML_METAL=ON \
  -DGGML_NATIVE=ON \
  -DLLAMA_BUILD_SERVER=ON

cmake --build "$BUILD_DIR" --config Release --target llama-server --parallel "$JOBS"

SERVER="$BUILD_DIR/bin/llama-server"
if [[ ! -x "$SERVER" ]]; then
  echo "Build completed but llama-server was not found at $SERVER." >&2
  exit 1
fi

echo
echo "Build complete. Detected llama.cpp devices:"
"$SERVER" --list-devices
echo
echo "To launch with automatic GPU offload when Metal is detected:"
echo "  LLAMA_SERVER=\"$SERVER\" LLAMA_GPU_LAYERS=auto \"$ROOT/scripts/amd-local-launch.sh\" /absolute/path/to/model.gguf"
echo
echo "To force CPU-only mode for comparison:"
echo "  LLAMA_SERVER=\"$SERVER\" LLAMA_GPU_LAYERS=0 \"$ROOT/scripts/amd-local-launch.sh\" /absolute/path/to/model.gguf"
