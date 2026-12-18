import unittest

from scripts.antigravity_gemini_gateway import to_openai, to_gemini, part_text


class GeminiAdapterTests(unittest.TestCase):
    def test_gemini_contents_and_system_instruction(self):
        request = to_openai({
            "systemInstruction": {"parts": [{"text": "Be concise"}]},
            "contents": [{"role": "user", "parts": [{"text": "Hello"}]}],
            "generationConfig": {"maxOutputTokens": 123, "topP": 0.8},
        })
        self.assertEqual(request["messages"][0]["role"], "system")
        self.assertEqual(request["messages"][1]["content"], "Hello")
        self.assertEqual(request["max_tokens"], 123)
        self.assertEqual(request["top_p"], 0.8)

    def test_function_declarations(self):
        request = to_openai({
            "contents": [{"role": "user", "parts": [{"text": "Run a test"}]}],
            "tools": [{"functionDeclarations": [{
                "name": "run_test", "description": "Run tests",
                "parameters": {"type": "object", "properties": {}},
            }]}],
        })
        self.assertEqual(request["tools"][0]["function"]["name"], "run_test")

    def test_tool_call_response(self):
        result = to_gemini({"choices": [{"finish_reason": "tool_calls", "message": {
            "content": None, "tool_calls": [{"function": {
                "name": "run_test", "arguments": "{\"target\": \"all\"}"
            }}]
        }}]})
        part = result["candidates"][0]["content"]["parts"][0]
        self.assertEqual(part["functionCall"]["name"], "run_test")
        self.assertEqual(part["functionCall"]["args"]["target"], "all")
        self.assertEqual(result["candidates"][0]["finishReason"], "TOOL_CALL")

    def test_function_results_are_not_discarded(self):
        value = part_text([{"functionResponse": {"name": "run_test", "response": {"ok": True}}}])
        self.assertIn("Function result", value)
        self.assertIn("run_test", value)


if __name__ == "__main__":
    unittest.main()
