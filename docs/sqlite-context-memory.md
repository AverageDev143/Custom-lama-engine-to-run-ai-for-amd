# SQLite Context Memory Proxy

The context-memory proxy archives conversation messages locally in SQLite and builds a smaller prompt for llama-server. It is designed for small-memory systems where keeping every old turn in the live KV cache prevents additional model layers from fitting on the GPU.

## Architecture

- context-memory-proxy.py stores message history in a SQLite database using WAL mode and an FTS5 full-text index.
- The proxy retrieves relevant older messages for the latest user query.
- The proxy keeps system/developer instructions and the newest conversation turns, then adds a bounded memory-retrieval message.
- Old messages remain in SQLite; they are not deleted when omitted from the live prompt.
- Pinned facts can be stored separately and are included in retrieval context.
- The proxy supports ordinary JSON and SSE streaming chat-completions requests.

This is lossless archival plus retrieval-based prompt compaction, not a claim that the original model context window or KV cache is extended. Retrieved records are still tokens when inserted into the prompt. The prompt budget is an estimate (roughly characters divided by three), so leave headroom for output tokens and multimodal content.

## Run with a 4K live context

1. Start llama-server on port 9932 with the target context of 4096. Keep the normal model preflight and GPU-memory checks enabled.
2. In a second PowerShell terminal, from the project root run:

   .\scripts\start-context-memory.ps1 -Port 9931 -UpstreamPort 9932 -PromptBudget 3000

3. Point OpenAI-compatible clients to http://127.0.0.1:9931/v1. The proxy forwards to llama-server at http://127.0.0.1:9932.
4. Use a stable conversation identifier for isolation: send the X-Conversation-ID: project-or-chat-id header with each request. If absent, the proxy uses the request's user field or the shared default conversation.
5. Stop the proxy with .\scripts\start-context-memory.ps1 -Stop.

The upstream API key defaults to local-engine, matching the launcher default. Override it with -UpstreamApiKey if the llama-server was started with a different key.

## Inspect or pin memory

The default database is:

%LOCALAPPDATA%\AMDLocalAI\memory\context.db

Show the default conversation's archive count:

python .\scripts\context-memory-proxy.py --stats

Pin an exact fact so it is always available to retrieval:

python .\scripts\context-memory-proxy.py --pin default gpu-budget "Keep Vulkan allocation below 7168 MiB."

The proxy binds to loopback only. The database contains conversation text in plain local SQLite storage; protect the Windows account and database file as you would any other private chat archive.

## Current limitations

- Retrieval is lexical FTS5 search, not embedding-based semantic search.
- Automatic LLM-generated hierarchical summaries are not enabled yet. They would require additional inference calls and should be benchmarked against their cost before being used during normal generation.
- A client that does not send a stable conversation ID will share the default archive with other local requests.
- The proxy currently targets /v1/chat/completions; other API routes are passed through without memory compaction.
- The token estimator is deliberately conservative but is not the model's exact tokenizer. Keep the prompt budget below the model context size.
