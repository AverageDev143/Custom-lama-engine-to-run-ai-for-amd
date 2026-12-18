#!/usr/bin/env python3
"""Small Gemini REST compatibility layer for Antigravity CLI -> local llama.cpp.

This is a protocol adapter, not an official Google component. It accepts the
Gemini generateContent/streamGenerateContent/countTokens routes and forwards
requests to the local OpenAI-compatible context gateway.
"""
from __future__ import annotations

import argparse
import json
import re
import threading
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


def request_json(url: str, payload: dict, timeout: int = 600) -> dict:
    data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as response:
        return json.loads(response.read().decode("utf-8"))


def part_text(parts: list[dict]) -> str:
    rendered = []
    for part in parts:
        if not isinstance(part, dict):
            continue
        if "text" in part:
            rendered.append(str(part["text"]))
        elif "functionCall" in part:
            rendered.append("[Function call] " + json.dumps(part["functionCall"], ensure_ascii=False))
        elif "functionResponse" in part:
            rendered.append("[Function result] " + json.dumps(part["functionResponse"], ensure_ascii=False))
        elif "inlineData" in part:
            rendered.append("[Inline media omitted by text-only local adapter]")
    return "\\n".join(rendered)


def to_openai(payload: dict) -> dict:
    messages = []
    system = payload.get("systemInstruction", {}).get("parts", [])
    if system:
        messages.append({"role": "system", "content": part_text(system)})
    for item in payload.get("contents", []):
        role = "assistant" if item.get("role") == "model" else "user"
        parts = item.get("parts", [])
        text_value = part_text(parts)
        # Preserve non-text part metadata as a textual marker instead of silently dropping it.
        nontext = [p for p in parts if isinstance(p, dict) and "text" not in p]
        if nontext:
            text_value += "\n[Non-text Gemini parts were supplied; this local text adapter cannot process image/audio payloads.]"
        messages.append({"role": role, "content": text_value})
    generation = payload.get("generationConfig", {})
    result = {
        "model": payload.get("model", "local-model"),
        "messages": messages,
        "temperature": generation.get("temperature", 0.7),
        "top_p": generation.get("topP", 1.0),
        "max_tokens": generation.get("maxOutputTokens", 512),
        "stream": False,
    }
    declarations = []
    for tool in payload.get("tools", []):
        for declaration in tool.get("functionDeclarations", []):
            declarations.append({
                "type": "function",
                "function": {
                    "name": declaration.get("name", "tool"),
                    "description": declaration.get("description", ""),
                    "parameters": declaration.get("parameters", {"type": "object", "properties": {}}),
                },
            })
    if declarations:
        result["tools"] = declarations
    stop = generation.get("stopSequences")
    if stop:
        result["stop"] = stop
    return result


def to_gemini(response: dict) -> dict:
    choices = response.get("choices") or []
    message = choices[0].get("message", {}) if choices else {}
    content = message.get("content") or ""
    finish = choices[0].get("finish_reason") if choices else "stop"
    tool_calls = message.get("tool_calls") or []
    parts = []
    if content:
        parts.append({"text": content})
    for call in tool_calls:
        function = call.get("function", {})
        try:
            arguments = json.loads(function.get("arguments") or "{}")
        except ValueError:
            arguments = {"raw_arguments": function.get("arguments", "")}
        parts.append({"functionCall": {"name": function.get("name", "tool"), "args": arguments}})
    reason = "MAX_TOKENS" if finish == "length" else ("TOOL_CALL" if tool_calls else "STOP")
    usage = response.get("usage", {})
    return {
        "candidates": [{
            "content": {"role": "model", "parts": parts or [{"text": ""}]},
            "finishReason": reason,
            "index": 0,
        }],
        "usageMetadata": {
            "promptTokenCount": usage.get("prompt_tokens", 0),
            "candidatesTokenCount": usage.get("completion_tokens", 0),
            "totalTokenCount": usage.get("total_tokens", 0),
        },
        "modelVersion": response.get("model", "local-model"),
    }


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:
        print("[antigravity-gateway] " + fmt % args, flush=True)

    def send_json(self, status: int, payload: dict) -> None:
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:
        self.send_json(200, {"models": [{"name": "models/local-model", "supportedGenerationMethods": ["generateContent", "streamGenerateContent", "countTokens"]}]})

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length", "0"))
        try:
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            path = urlsplit(self.path).path
            match = re.search(r"/models/([^/:]+):(generateContent|streamGenerateContent|countTokens)$", path)
            if not match:
                self.send_json(404, {"error": {"code": 404, "message": "Unsupported Gemini route", "status": "NOT_FOUND"}})
                return
            model, action = match.groups()
            if action == "countTokens":
                # Use llama.cpp's own tokenizer via the context gateway.
                text = "\n".join(part_text(c.get("parts", [])) for c in payload.get("contents", []))
                token_result = request_json(self.server.tokenize_url, {"content": text, "add_special": False})
                self.send_json(200, {"totalTokens": len(token_result.get("tokens", []))})
                return
            request = to_openai(payload)
            request["model"] = model
            result = request_json(self.server.openai_url, request)
            converted = to_gemini(result)
            if action == "generateContent":
                self.send_json(200, converted)
                return
            # Server-sent event format expected by Gemini streaming clients.
            data = json.dumps(converted, ensure_ascii=False).encode("utf-8")
            frame = b"data: " + data + b"\n\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(len(frame)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(frame)
        except (ValueError, KeyError, urllib.error.URLError, TimeoutError) as exc:
            self.send_json(502, {"error": {"code": 502, "message": str(exc), "status": "UNAVAILABLE"}})
        finally:
            self.close_connection = True


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=9933)
    parser.add_argument("--openai-url", default="http://127.0.0.1:9932/v1/chat/completions")
    parser.add_argument("--tokenize-url", default="http://127.0.0.1:9932/tokenize")
    args = parser.parse_args()
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    server.daemon_threads = True
    server.openai_url = args.openai_url
    server.tokenize_url = args.tokenize_url
    print(f"[antigravity-gateway] Gemini-compatible endpoint: http://{args.host}:{args.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
