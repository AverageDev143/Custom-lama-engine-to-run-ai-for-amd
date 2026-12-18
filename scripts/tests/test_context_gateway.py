import importlib.util
import sys
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "context-gateway.py"
SPEC = importlib.util.spec_from_file_location("context_gateway", SCRIPT)
assert SPEC and SPEC.loader
gateway = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = gateway
SPEC.loader.exec_module(gateway)


class ContextCompactionTests(unittest.TestCase):
    def setUp(self):
        self.messages = (
            [{"role": "system", "content": "Follow the project rules."}]
            + [{"role": "user", "content": f"Question {i}"} for i in range(1, 7)]
            + [{"role": "assistant", "content": f"Answer {i}"} for i in range(1, 7)]
        )

    def test_compacts_old_history_and_keeps_recent_messages(self):
        def count(_upstream, messages, _headers):
            return len(messages) * 100

        with mock.patch.object(gateway, "apply_template", side_effect=lambda _u, m, _h: "x" * (len(m) * 100)), \
             mock.patch.object(gateway, "count_tokens", side_effect=lambda _u, prompt, _h: len(prompt)), \
             mock.patch.object(gateway, "post_json", return_value={
                 "choices": [{"message": {"content": "The user asked six questions and received six answers."}}]
             }):
            compacted, tokens, changed = gateway.compact_messages(
                self.messages, "local-model", "http://127.0.0.1:9931", {},
                context_tokens=1000, reserve_tokens=200, keep_recent=4
            )
        self.assertTrue(changed)
        self.assertLessEqual(tokens, 800)
        self.assertEqual(compacted[0], self.messages[0])
        self.assertIn("Automatically compacted memory", compacted[1]["content"])
        self.assertEqual(compacted[-4:], self.messages[-4:])

    def test_does_not_compact_when_under_budget(self):
        with mock.patch.object(gateway, "apply_template", return_value="short"), \
             mock.patch.object(gateway, "count_tokens", return_value=10), \
             mock.patch.object(gateway, "post_json") as summarize:
            compacted, tokens, changed = gateway.compact_messages(
                self.messages[:2], "local-model", "http://127.0.0.1:9931", {},
                context_tokens=4096, reserve_tokens=768, keep_recent=8
            )
        self.assertFalse(changed)
        self.assertEqual(tokens, 42)  # 10 tokenizer tokens + 32-token safety margin
        self.assertEqual(compacted, self.messages[:2])
        summarize.assert_not_called()

    def test_refuses_when_only_recent_messages_exceed_budget(self):
        messages = [{"role": "user", "content": "very long"}]
        with mock.patch.object(gateway, "apply_template", return_value="x" * 2000), \
             mock.patch.object(gateway, "count_tokens", return_value=2000):
            with self.assertRaisesRegex(ValueError, "no older turns"):
                gateway.compact_messages(
                    messages, "local-model", "http://127.0.0.1:9931", {},
                    context_tokens=1024, reserve_tokens=256, keep_recent=8
                )


if __name__ == "__main__":
    unittest.main()
