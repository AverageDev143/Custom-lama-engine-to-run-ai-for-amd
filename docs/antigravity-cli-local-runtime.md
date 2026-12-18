# Antigravity CLI local runtime

This integration targets the Antigravity CLI (agy) in a terminal, not the desktop IDE. Google documents custom Gemini-compatible endpoints for the CLI through GOOGLE_GEMINI_BASE_URL; the desktop IDE does not document this custom endpoint feature.

## One-command Windows launch

From the repository root, run:

    scripts\antigravity-local.cmd

The command:
1. Starts the existing protected llama.cpp launcher (model discovery, RAM preflight, llama.cpp automatic fit, lazy loading and MoE cache fitting).
2. Waits for the local model server health endpoint.
3. Starts the Gemini protocol adapter on port 9933.
4. Temporarily sets Antigravity CLI's modelProvider to gemini, sets a local placeholder API key and points GOOGLE_GEMINI_BASE_URL at the adapter.
5. Runs agy; when it exits, the local processes are stopped and the prior CLI settings file is restored.

Install Python 3, build/install llama-server.exe, and install Antigravity CLI first. Run agy once interactively to complete normal account setup. The wrapper temporarily changes only the CLI settings provider while it runs; it backs up and restores the settings file.

## Safety scope

The runtime includes a conservative model preflight, llama.cpp --fit on with a GPU memory margin, lazy model loading, MoE cache fitting, single-slot/small-batch defaults, live OS RAM monitoring, health checks, and automatic shutdown when a safety threshold is crossed or the context gateway dies. These are defensive controls, not a hardware-level sandbox. They cannot guarantee recovery from GPU driver resets, device hangs, power/thermal faults, kernel crashes, or abrupt allocation spikes. VRAM telemetry and reliable pre-allocation reservation vary by GPU vendor/driver; this build does not claim universal VRAM crash prevention.

## Adapter limitations

The adapter implements basic Gemini generateContent, streamGenerateContent (one completed SSE event, not token-by-token streaming), and countTokens routes. It is a compatibility layer, not a full Gemini implementation. Image/audio inputs, function/tool calling, structured output, safety settings, and some CLI features are not translated yet. Use a text-only local coding/chat workflow and expect some Antigravity features to be unavailable. The countTokens route is an estimate, not the model tokenizer's exact count; request context enforcement still happens in the downstream tokenizer-aware gateway.

This does not make a local model behave like a hosted Gemini model, and the adapter is not an official Google component. The local model must support the prompt format and tool-free text requests sent by the CLI.
