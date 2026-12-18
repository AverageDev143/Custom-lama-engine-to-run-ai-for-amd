"""Unit tests for the conservative launcher memory preflight."""
from __future__ import annotations
import contextlib, importlib.util, io, json, sys, tempfile, unittest
from pathlib import Path
from unittest import mock
SCRIPT = Path(__file__).resolve().parents[1] / "preflight-model.py"
SPEC = importlib.util.spec_from_file_location("preflight_model", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
preflight = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = preflight
SPEC.loader.exec_module(preflight)

class PreflightTests(unittest.TestCase):
    def run_preflight(self, available, total, model_size, extra=None):
        with tempfile.TemporaryDirectory() as directory:
            model = Path(directory) / "fixture.gguf"
            with model.open("wb") as handle:
                handle.truncate(model_size)
            argv = [str(SCRIPT), str(model), "--json"] + (extra or [])
            stdout, stderr = io.StringIO(), io.StringIO()
            with mock.patch.object(preflight, "available_memory", return_value=(available, total)), mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                code = preflight.main()
            payload = json.loads(stdout.getvalue()) if stdout.getvalue().strip() else None
            return code, payload, stderr.getvalue()

    def test_context_is_reduced_when_memory_is_limited(self):
        code, payload, _ = self.run_preflight(5 * preflight.GIB, 16 * preflight.GIB, 2 * preflight.GIB)
        self.assertEqual(code, 0)
        self.assertEqual(payload["recommended_context"], 2048)

    def test_low_memory_is_blocked_by_default(self):
        code, payload, stderr = self.run_preflight(preflight.GIB, 16 * preflight.GIB, preflight.GIB)
        self.assertEqual(code, 3)
        self.assertIsNone(payload)
        self.assertIn("BLOCKED", stderr)

    def test_low_memory_override_is_explicit(self):
        code, payload, _ = self.run_preflight(preflight.GIB, 16 * preflight.GIB, preflight.GIB, ["--allow-low-memory"])
        self.assertEqual(code, 0)
        self.assertEqual(payload["recommended_context"], 1024)

    def test_large_model_is_marked_high_risk(self):
        code, payload, _ = self.run_preflight(preflight.GIB, 16 * preflight.GIB, 2 * preflight.GIB, ["--allow-low-memory"])
        self.assertEqual(code, 0)
        self.assertEqual(payload["risk"], "high")

if __name__ == "__main__":
    unittest.main()