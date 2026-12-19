#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="$(command -v python3 || true)"
[[ -n "$PYTHON" ]] || { echo "Python 3 is required for model discovery and memory preflight." >&2; exit 1; }
ALLOW_LOW_MEMORY="$(printenv LOCAL_AI_ALLOW_LOW_MEMORY || echo 0)"
MOE_CPU_SHARE="$(printenv LLAMA_MOE_CACHE_CPU_SHARE || true)"
GPU_LAYERS="$(printenv LLAMA_GPU_LAYERS || echo auto)"

if [[ $# -gt 0 && ( "$1" == "--help" || "$1" == "-h" ) ]]; then
  echo "Usage: scripts/amd-local-launch.sh [model.gguf] [-- extra-llama-server-args]"
  echo "Omit model.gguf to discover GGUF models in LM Studio and Unsloth/Hugging Face caches."
  echo "Set LLAMA_GPU_LAYERS=auto (default), 0, or a layer count to control GPU offload."
  echo "Set LOCAL_AI_ALLOW_LOW_MEMORY=1 to bypass the low-memory launch block (not recommended)."
  exit 0
fi

if [[ $# -gt 0 && "$1" != --* ]]; then
  MODEL="$1"
  shift
else
  MODEL="$("$PYTHON" -c 'import json,subprocess,sys; p=sys.argv[1]; rows=json.loads(subprocess.check_output([sys.executable,p,"--format","gguf","--json"])); [print("[%d] %s | %s GiB | %s\n    %s" % (i,x["name"],x["size_gib"],x["source"],x["display_path"]),file=sys.stderr) for i,x in enumerate(rows,1)]; print("Select model number:",file=sys.stderr); n=int(sys.stdin.readline()); sys.exit(2) if n<1 or n>len(rows) else print(rows[n-1]["path"])' "$ROOT/scripts/discover-local-models.py")"
fi
[[ -f "$MODEL" ]] || { echo "Model not found: $MODEL" >&2; exit 2; }

CONTEXT="$(printenv LLAMA_CONTEXT || echo 4096)"
PARALLEL="$(printenv LLAMA_PARALLEL || echo 1)"
PORT="$(printenv LLAMA_PORT || echo 9931)"
FIT_TARGET="$(printenv LLAMA_FIT_TARGET || echo 1024)"
if [[ "$ALLOW_LOW_MEMORY" == "1" ]]; then
  PREFLIGHT_JSON="$("$PYTHON" "$ROOT/scripts/preflight-model.py" "$MODEL" --requested-context "$CONTEXT" --json --allow-low-memory)"
else
  if ! PREFLIGHT_JSON="$("$PYTHON" "$ROOT/scripts/preflight-model.py" "$MODEL" --requested-context "$CONTEXT" --json)"; then
    echo "Memory preflight blocked launch. Close other applications; override only with LOCAL_AI_ALLOW_LOW_MEMORY=1." >&2
    exit 3
  fi
fi
RISK="$("$PYTHON" -c 'import json,sys; print(json.loads(sys.argv[1])["risk"])' "$PREFLIGHT_JSON")"
if [[ "$RISK" == "high" ]]; then
  echo "WARNING: model file is much larger than currently available RAM; heavy paging may freeze the system."
  read -r -p "Continue anyway? Type YES to continue: " CONFIRM
  [[ "$CONFIRM" == "YES" ]] || { echo "Launch cancelled by memory safety guard." >&2; exit 4; }
fi
SAFE_CONTEXT="$("$PYTHON" -c 'import json,sys; print(json.loads(sys.argv[1])["recommended_context"])' "$PREFLIGHT_JSON")"
if (( SAFE_CONTEXT < CONTEXT )); then
  echo "Reducing context from $CONTEXT to $SAFE_CONTEXT to protect available RAM."
  CONTEXT="$SAFE_CONTEXT"
fi
"$PYTHON" -c 'import json,sys; x=json.loads(sys.argv[1]); print("Memory preflight: model={:.2f} GiB | available RAM={:.2f} GiB | risk={}".format(x["model_size_gib"],x["available_ram_gib"],x["risk"]))' "$PREFLIGHT_JSON"

SERVER="$(printenv LLAMA_SERVER || true)"
if [[ -z "$SERVER" ]]; then SERVER="$ROOT/build/bin/llama-server"; fi
if [[ ! -x "$SERVER" ]]; then SERVER="$(command -v llama-server || true)"; fi
[[ -n "$SERVER" && -x "$SERVER" ]] || { echo 'llama-server not found; build it or set LLAMA_SERVER.' >&2; exit 1; }

echo "AMD Local Engine - protected launch"
echo "OS: $(uname -s) $(uname -m)"
if command -v sysctl >/dev/null 2>&1; then sysctl -n machdep.cpu.brand_string 2>/dev/null || true; fi
if command -v system_profiler >/dev/null 2>&1; then system_profiler SPDisplaysDataType 2>/dev/null | grep -E 'Chipset Model|VRAM|Metal' || true; fi
echo "llama.cpp devices:"
DEVICE_LIST="$("$SERVER" --list-devices 2>&1)"
printf "%s\\n" "$DEVICE_LIST"
GPU_ARGS=()
if [[ "$GPU_LAYERS" == "auto" ]]; then
  if printf "%s\\n" "$DEVICE_LIST" | grep -Eiq '^[[:space:]]*(Metal|Vulkan|ROCm|CUDA|SYCL|OpenCL)[0-9]*:'; then
    GPU_LAYERS=99
  else
    GPU_LAYERS=0
  fi
fi
if [[ "$GPU_LAYERS" =~ ^[0-9]+$ ]]; then
  if (( GPU_LAYERS > 0 )); then
    GPU_ARGS=(--n-gpu-layers "$GPU_LAYERS")
    echo "GPU offload requested: up to $GPU_LAYERS layers (memory fitting remains enabled)."
  else
    echo "GPU offload disabled or no supported GPU backend detected; using CPU path."
  fi
else
  echo "Invalid LLAMA_GPU_LAYERS='$GPU_LAYERS' (use auto, 0, or a non-negative integer)." >&2
  exit 2
fi
echo "API: http://127.0.0.1:$PORT"
echo "Metrics: http://127.0.0.1:$PORT/metrics"
echo "Slots: http://127.0.0.1:$PORT/slots"
echo "Safety: context=$CONTEXT, batch=256, ubatch=128, fit margin=$FIT_TARGET MiB, parallel=$PARALLEL"

if [[ -n "$MOE_CPU_SHARE" ]]; then
  exec "$SERVER" --model "$MODEL" "${GPU_ARGS[@]}" --ctx-size "$CONTEXT" --parallel "$PARALLEL" --batch-size 256 --ubatch-size 128 --fit on --fit-ctx 1024 --fit-target "$FIT_TARGET" --host 127.0.0.1 --port "$PORT" --metrics --slots --moe-cache-fit --lazy-mode auto --moe-cache-cpu-share "$MOE_CPU_SHARE" "$@"
else
  exec "$SERVER" --model "$MODEL" "${GPU_ARGS[@]}" --ctx-size "$CONTEXT" --parallel "$PARALLEL" --batch-size 256 --ubatch-size 128 --fit on --fit-ctx 1024 --fit-target "$FIT_TARGET" --host 127.0.0.1 --port "$PORT" --metrics --slots --moe-cache-fit --lazy-mode auto "$@"
fi
