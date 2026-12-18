#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [[ $# -gt 0 && ( "$1" == "--help" || "$1" == "-h" ) ]]; then
  echo "Usage: scripts/amd-local-launch.sh [model.gguf] [-- extra-llama-server-args]"
  echo "Omit model.gguf to discover models in LM Studio and Unsloth/Hugging Face caches."
  exit 0
fi
if [[ $# -gt 0 && "$1" != --* ]]; then
  MODEL="$1"
  shift
else
  command -v python3 >/dev/null 2>&1 || { echo "Python 3 is required for automatic model discovery." >&2; exit 1; }
  MODEL="$(python3 -c 'import json,subprocess,sys; p=sys.argv[1]; rows=json.loads(subprocess.check_output([sys.executable,p,"--format","gguf","--json"])); [print("[%d] %s | %s GiB | %s\\n    %s" % (i,x["name"],x["size_gib"],x["source"],x["display_path"]),file=sys.stderr) for i,x in enumerate(rows,1)]; print("Select model number:",file=sys.stderr); n=int(sys.stdin.readline()); sys.exit(2) if n<1 or n>len(rows) else print(rows[n-1]["path"])' "$ROOT/scripts/discover-local-models.py")"
fi
[[ -f "$MODEL" ]] || { echo "Model not found: $MODEL" >&2; exit 2; }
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
echo "API: http://127.0.0.1:$PORT"
echo "Metrics: http://127.0.0.1:$PORT/metrics"
echo "Slots: http://127.0.0.1:$PORT/slots"
if [[ -n "$(printenv LLAMA_MOE_CACHE_CPU_SHARE || true)" ]]; then
  exec "$SERVER" --model "$MODEL" --ctx-size "$CONTEXT" --parallel "$PARALLEL" --fit on --fit-target "$FIT_TARGET" --host 127.0.0.1 --port "$PORT" --metrics --slots --moe-cache-fit --lazy-mode auto --moe-cache-cpu-share "$(printenv LLAMA_MOE_CACHE_CPU_SHARE)" "$@"
else
  exec "$SERVER" --model "$MODEL" --ctx-size "$CONTEXT" --parallel "$PARALLEL" --fit on --fit-target "$FIT_TARGET" --host 127.0.0.1 --port "$PORT" --metrics --slots --moe-cache-fit --lazy-mode auto "$@"
fi
