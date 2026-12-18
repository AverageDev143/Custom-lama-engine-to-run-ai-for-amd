#!/usr/bin/env bash
set -euo pipefail
if [[ $# -lt 1 ]]; then echo 'Usage: scripts/amd-local-launch.sh model.gguf'; exit 0; fi
if [[ "$1" == "--help" || "$1" == "-h" ]]; then echo "Usage: $0 model.gguf"; exit 0; fi
MODEL="$1"; shift
[[ -f "$MODEL" ]] || { echo "Model not found: $MODEL" >&2; exit 2; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SERVER="$(printenv LLAMA_SERVER || true)"
if [[ -z "$SERVER" ]]; then SERVER="$ROOT/build/bin/llama-server"; fi
if [[ ! -x "$SERVER" ]]; then SERVER="$(command -v llama-server || true)"; fi
[[ -n "$SERVER" && -x "$SERVER" ]] || { echo 'llama-server not found; build it or set LLAMA_SERVER.' >&2; exit 1; }
CONTEXT="$(printenv LLAMA_CONTEXT || echo 8192)"
PARALLEL="$(printenv LLAMA_PARALLEL || echo 1)"
PORT="$(printenv LLAMA_PORT || echo 9931)"
FIT_TARGET="$(printenv LLAMA_FIT_TARGET || echo 1024)"
echo 'AMD Local Engine - adaptive launch'
echo "OS: $(uname -s) $(uname -m)"
if command -v sysctl >/dev/null 2>&1; then sysctl -n machdep.cpu.brand_string 2>/dev/null || true; sysctl -n hw.memsize 2>/dev/null || true; fi
if command -v system_profiler >/dev/null 2>&1; then system_profiler SPDisplaysDataType 2>/dev/null | grep -E 'Chipset Model|VRAM|Metal' || true; fi
echo 'llama.cpp devices:'
"$SERVER" --list-devices
ARGS=(--model "$MODEL" --ctx-size "$CONTEXT" --parallel "$PARALLEL" --fit on --fit-target "$FIT_TARGET" --host 127.0.0.1 --port "$PORT" --metrics --slots --moe-cache-fit --lazy-mode auto)
CPU_SHARE="$(printenv LLAMA_MOE_CACHE_CPU_SHARE || true)"
if [[ -n "$CPU_SHARE" ]]; then ARGS+=(--moe-cache-cpu-share "$CPU_SHARE"); fi
ARGS+=("$@")
echo "API: http://127.0.0.1:$PORT"
echo "Metrics: http://127.0.0.1:$PORT/metrics"
echo "Slots: http://127.0.0.1:$PORT/slots"
exec "$SERVER" "${ARGS[@]}"
