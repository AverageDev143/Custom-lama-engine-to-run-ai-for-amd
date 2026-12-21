import importlib.util
import json
import pathlib
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.request import Request, urlopen

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "scripts" / "context-memory-proxy.py"
SPEC = importlib.util.spec_from_file_location("context_memory_proxy", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class FakeLlamaHandler(BaseHTTPRequestHandler):
    received = None

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        type(self).received = json.loads(self.rfile.read(length))
        body = json.dumps({
            "choices": [{"message": {"role": "assistant", "content": "fake-upstream-ok"}}]
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass


class ContextMemoryProxyTests(unittest.TestCase):
    def test_archive_retrieval_and_compaction(self):
        with tempfile.TemporaryDirectory() as temp:
            db = MODULE.MemoryStore(pathlib.Path(temp) / "memory.db")
            db.add("chat-a", "user", "Use Q4 KV cache and offload exactly 30 GPU layers.", "turn-1")
            db.add("chat-a", "assistant", "That is the stable configuration.", "turn-1")
            db.add("chat-a", "user", "What GPU layer setting?", "turn-2")
            hits = db.retrieve("chat-a", "What GPU layer setting?", 6)
            self.assertTrue(any("30 GPU layers" in hit["text"] for hit in hits))
            self.assertFalse(any(hit["text"] == "What GPU layer setting?" for hit in hits))
            db.pin("chat-a", "budget", "Vulkan memory cap is 7168 MiB.")
            self.assertTrue(any("7168 MiB" in h["text"] for h in db.retrieve("chat-a", "Vulkan memory cap", 6)))
            original = [{"role": "system", "content": "Follow system instructions."}]
            original += [{"role": "user", "content": f"filler message {i} " + ("x" * 160)} for i in range(20)]
            compacted = MODULE.compact_messages(original, hits, 160)
            self.assertLess(len(compacted), len(original))
            self.assertEqual(compacted[0]["role"], "system")

    def test_http_proxy_injects_retrieved_memory(self):
        with tempfile.TemporaryDirectory() as temp:
            FakeLlamaHandler.received = None
            upstream = ThreadingHTTPServer(("127.0.0.1", 0), FakeLlamaHandler)
            proxy = ThreadingHTTPServer(("127.0.0.1", 0), MODULE.ProxyHandler)
            proxy.store = MODULE.MemoryStore(pathlib.Path(temp) / "memory.db")
            proxy.upstream = f"http://127.0.0.1:{upstream.server_port}"
            proxy.prompt_budget = 180
            proxy.retrieval_limit = 6
            proxy.timeout = 10
            proxy.upstream_api_key = "local-engine"
            threads = [
                threading.Thread(target=upstream.serve_forever, daemon=True),
                threading.Thread(target=proxy.serve_forever, daemon=True),
            ]
            for thread in threads:
                thread.start()
            try:
                messages = [
                    {"role": "system", "content": "You are a helpful assistant."},
                    {"role": "user", "content": "Remember this exact setting: Inkling uses Q4 KV and 30 GPU layers."},
                    {"role": "assistant", "content": "Saved."},
                ]
                messages += [
                    {"role": "user", "content": f"Unrelated filler {i} " + ("z" * 180)}
                    for i in range(12)
                ]
                messages.append({"role": "user", "content": "What were the Inkling GPU layers and KV setting?"})
                payload = json.dumps({"model": "test", "messages": messages}).encode()
                req = Request(
                    f"http://127.0.0.1:{proxy.server_port}/v1/chat/completions",
                    data=payload,
                    headers={"Content-Type": "application/json", "X-Conversation-ID": "chat-a"},
                )
                with urlopen(req, timeout=10) as response:
                    result = json.loads(response.read())
                self.assertEqual(result["choices"][0]["message"]["content"], "fake-upstream-ok")
                forwarded = FakeLlamaHandler.received["messages"]
                memory_system = "\n".join(
                    m.get("content", "") for m in forwarded if m.get("role") == "system"
                )
                self.assertIn("30 GPU layers", memory_system)
                self.assertLess(len(forwarded), len(messages))
                self.assertEqual(proxy.store.stats("chat-a")["messages"], len(messages) + 1)
            finally:
                proxy.shutdown()
                upstream.shutdown()
                proxy.server_close()
                upstream.server_close()


if __name__ == "__main__":
    unittest.main()
