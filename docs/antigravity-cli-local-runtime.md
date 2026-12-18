# Antigravity CLI local runtime

This integration targets the Antigravity CLI (agy) in a terminal, not the desktop IDE. The CLI wrapper uses a Gemini-compatible adapter; it is separate from the OpenAI-compatible context gateway.

## One-command Windows launch

From the repository root, run:

    scripts\antigravity-local.cmd

The command starts the protected llama.cpp launcher, waits for model health, starts the Gemini protocol adapter on port 9933, temporarily configures the CLI to use the adapter, and restores the previous CLI settings after the CLI exits.

Install Python 3, build/install llama-server, and install Antigravity CLI first. Run agy once interactively to complete normal account setup.

## Adapter limitations

The adapter implements basic Gemini generateContent, streamGenerateContent (currently one completed SSE event, not token-by-token streaming), and countTokens routes. It includes basic conversion for some function declarations and function calls, but does not implement the full Gemini tool/function lifecycle. Image/audio inputs, structured output, safety settings, and some CLI features are not fully supported. Treat this as an experimental text-first compatibility layer, not a complete Gemini implementation or official Google component.

The adapter's countTokens response is an estimate. Actual OpenAI-compatible context enforcement is performed by the downstream context gateway using llama.cpp's tokenizer.

## Safety

The runtime guard monitors available system RAM and stops the model server when configured thresholds are crossed. It is not a VRAM guard and cannot guarantee protection from GPU driver resets, device hangs, thermal/power faults, kernel crashes, or sudden allocation spikes.

All local endpoints bind to loopback by default. Do not expose them to a LAN or the public internet without authentication and a deliberate security review.
