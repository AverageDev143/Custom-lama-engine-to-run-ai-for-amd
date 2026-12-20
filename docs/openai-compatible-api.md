# OpenAI-compatible API and client setup

The launcher starts llama.cpp as a background process, waits for /health, and opens a terminal chat. The server stays alive after /exit so other local clients can use it.

## Local API

- Base URL: http://127.0.0.1:9931/v1
- Chat completions: POST /v1/chat/completions
- Model list: GET /v1/models
- API key: local-engine by default
- Bind address: 127.0.0.1 only (not exposed to your LAN)

Start with:

~~~powershell
.\run-ai.ps1
~~~

Terminal chat commands: /clear, /status, /exit. /exit closes the chat but leaves the API server running. Stop it with:

~~~powershell
.\scripts\stop-ai.ps1
~~~

To start the API without terminal chat:

~~~powershell
.\run-ai.ps1 -NoTerminalChat
~~~

Logs and PID are stored in %LOCALAPPDATA%\AMDLocalAI\.

## Configure Hermes and other OpenAI clients

After the server is running, in the same PowerShell window:

~~~powershell
.\scripts\setup-clients.ps1
~~~

The helper discovers the model ID from /v1/models, sets OpenAI environment variables for that PowerShell session, and configures Hermes using its hermes config set commands when the CLI is installed.

For manual Hermes setup, run hermes model and select Custom endpoint, then use:

- Base URL: http://127.0.0.1:9931/v1
- API key: local-engine
- Model: the ID returned by GET /v1/models

Other OpenAI-compatible clients use the same three values. The helper sets OPENAI_BASE_URL, OPENAI_API_KEY, OPENAI_MODEL, and LLM_MODEL in the current shell for clients that read those variables.

## Google Antigravity CLI limitation

The current Google Antigravity CLI custom endpoint setting (GOOGLE_GEMINI_BASE_URL) expects a Gemini-compatible API. This engine exposes the OpenAI Chat Completions API, so the two protocols are not directly interchangeable. Do not point GOOGLE_GEMINI_BASE_URL at this server and expect it to work. Use Hermes or another client that supports OpenAI-compatible /v1/chat/completions.

## Example API test

~~~powershell
$headers = @{ Authorization = "Bearer local-engine" }
$body = @{
  model = "MODEL_ID_FROM_V1_MODELS"
  messages = @(@{ role = "user"; content = "Reply with API connection successful." })
} | ConvertTo-Json -Depth 8
Invoke-RestMethod -Uri "http://127.0.0.1:9931/v1/chat/completions" -Method Post -Headers $headers -ContentType "application/json" -Body $body
~~~

Keep the server on loopback. The default key is intended for local client compatibility, not for exposing the server to other computers or the internet.
