# Live runtime protection, context compaction, and Antigravity

## What the launcher does now

The Windows and macOS/Linux launchers run scripts/runtime-guard.py as a supervisor.
It polls real operating-system memory telemetry once per second; the launch-time
model-size estimate is not used as the runtime safety signal.

Default stop thresholds:

| Phase | Minimum available physical RAM |
|---|---:|
| Model loading | 3,072 MiB |
| Model running | 2,048 MiB |

When /health reports that llama-server is ready, the supervisor switches from
the stricter loading threshold to the running threshold and starts the context
gateway. If available physical RAM falls below the active threshold, it logs
the reading, sends a graceful stop to the model server, and force-stops it only
if it does not exit. If memory telemetry fails, it stops rather than running
unmonitored. If the context gateway exits, the model is stopped too so clients
do not silently bypass compaction.

The supervisor also logs the server process working set where the operating
system exposes it. System available RAM is the hard stop signal because it
captures pressure from the model, other applications, drivers, and file cache.

### Change thresholds

Windows:

    .\scripts\amd-local-launch.ps1 -LoadFreeMiB 4096 -RunFreeMiB 2560

macOS/Linux:

    LOCAL_AI_MIN_FREE_RAM_LOAD_MIB=4096 LOCAL_AI_MIN_FREE_RAM_RUN_MIB=2560 ./scripts/amd-local-launch.sh

Keep the loading threshold greater than or equal to the running threshold.
These are physical-RAM thresholds, not VRAM thresholds. GPU allocation failures,
driver resets, thermal shutdowns, and kernel-level hangs cannot be prevented by
a user-space RAM monitor. Vendor VRAM telemetry is not consistently available
for every Vulkan/AMD driver combination, so the guard does not pretend to have
a reliable VRAM reading when the driver exposes none.

## Safe preflight without loading a model (Windows)

Before attempting inference, run the launcher in check-only mode:

    .\\scripts\\amd-local-launch.ps1 -CheckOnly

This performs model discovery/selection, the RAM preflight, checks for the llama-server executable, and asks llama.cpp to enumerate devices. It exits before starting the model server. It does not test actual model loading, VRAM allocation, generation speed, or GPU stability. If this check passes, it is still not a guarantee that a large model will load safely.

## Context compaction gateway

The launcher exposes two loopback APIs:

- Raw llama.cpp: http://127.0.0.1:9931/v1
- Protected API with automatic compaction: http://127.0.0.1:9932/v1

Use the second endpoint in clients. The gateway calls llama-server's
/apply-template endpoint to format the exact chat template, then /tokenize
to count tokens with the loaded model tokenizer. It reserves space for the
requested output budget, keeps the system/developer prefix and recent messages,
and summarizes older turns using the same local model when the prompt exceeds
the safe input budget. It checks the compacted prompt again before forwarding.
If the remaining recent messages still do not fit, it returns HTTP 413 instead
of sending an over-limit request.

Compaction is a semantic summary, not lossless archival. Keep important code,
tool outputs, and long-running project state in files or external memory. The
gateway preserves the most recent messages verbatim; older tool interactions
may be represented in the summary. It currently handles OpenAI-compatible
/v1/chat/completions requests and forwards other endpoints unchanged.
Multimodal payloads and unusual tool-call schemas should be validated with the
specific client before relying on them.

The server's own context-shift option is a different mechanism: it discards
older tokens to continue generation; it does not summarize their meaning.
The gateway's compaction layer summarizes older turns before inference.

## Antigravity connection

There are two different Google products/interfaces that are easy to mix up:

1. **Antigravity Python SDK** supports external OpenAI-compatible local servers.
   Connect it to the protected gateway on port 9932:

       pip install google-antigravity

   Example:

       import asyncio
       from google.antigravity import Agent, LocalOpenAIAgentConfig

       async def main():
           config = LocalOpenAIAgentConfig(
               model="MODEL_ID_FROM_LOCAL_SERVER",
               base_url="http://127.0.0.1:9932/v1",
           ).lightweight()

           async with Agent(config) as agent:
               response = await agent.chat("Inspect this project and explain its architecture.")
               async for token in response:
                   print(token, end="", flush=True)
               print()

       asyncio.run(main())

   Replace MODEL_ID_FROM_LOCAL_SERVER with the model ID returned by
http://127.0.0.1:9931/v1/models. The SDK's lightweight preset reduces
agent/tool overhead; the local gateway independently enforces the actual
model context budget using llama.cpp's tokenizer.

2. **Antigravity desktop IDE / CLI** is not the same integration surface.
   The desktop app's model settings do not document a general custom local
   OpenAI base URL. The CLI's GOOGLE_GEMINI_BASE_URL is for a Gemini-compatible
   endpoint, not the OpenAI-compatible endpoint exposed here. Do not paste the
   port-9932 URL into that Gemini setting. A separate Gemini-protocol adapter
   would be needed for the CLI; the SDK example above is the direct supported
   route for this engine.

All endpoints bind to loopback by default. Do not expose them to a LAN or the
public internet without authentication and a deliberate security review.
