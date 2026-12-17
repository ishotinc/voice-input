"""Model-free regression tests for preemption and loopback routing."""
import importlib.util
import threading
import unittest
import sys
from dataclasses import dataclass
from types import SimpleNamespace
from unittest.mock import patch
from pathlib import Path

spec = importlib.util.spec_from_file_location("worker", Path(__file__).parent / "Resources/mlx-server.py")
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


class TestWorker(unittest.TestCase):
    def test_cancel(self):
        gate = worker.Gate()
        started = threading.Event()
        def slow():
            started.set()
            while True:
                gate.check()
        def run():
            with self.assertRaises(InterruptedError):
                gate.run("old", slow)
        thread = threading.Thread(target=run)
        thread.start()
        self.assertTrue(started.wait(1))
        gate.cancel("old")
        thread.join(0.5)
        self.assertFalse(thread.is_alive())
        self.assertEqual(gate.run("", lambda: 42), 42)
        gate.cancel("late")
        with self.assertRaises(InterruptedError):
            gate.run("late", lambda: None)

    def test_exact_window_and_temperature_fallback(self):
        @dataclass
        class Result:
            audio_features: bytes

        calls = []
        class Model:
            def decode(self, segment, options):
                calls.append(segment)
                return Result(b"encoded")

        modules = {
            "mlx": SimpleNamespace(core=SimpleNamespace()), "mlx.core": SimpleNamespace(),
            "numpy": SimpleNamespace(asarray=memoryview),
            "mlx_whisper.whisper": SimpleNamespace(Whisper=Model, ResidualAttentionBlock=type("Block", (), {})),
            "mlx_whisper.decoding": SimpleNamespace(
                DecodingTask=SimpleNamespace(_get_audio_features=None), Inference=SimpleNamespace(logits=None)),
        }
        cache = dict(session="one", windows={}, complete=1, index=0, hits=0, features=None)
        with patch.dict(sys.modules, modules):
            worker.install_hooks(worker.Gate(), cache)
            model = Model()
            zero = SimpleNamespace(temperature=0, prompt="first")
            model.decode(b"mel", zero)
            model.decode(b"mel", SimpleNamespace(temperature=0.2, prompt="first"))
            self.assertEqual(calls, [b"mel", b"encoded"])
            cache.update(index=0, features=None)
            model.decode(b"mel", zero)
            self.assertEqual(cache["hits"], 1)
            model.decode(b"changed", zero)
            model.decode(b"mel", SimpleNamespace(temperature=0, prompt="other"))
            self.assertEqual(calls[-2:], [b"changed", b"mel"])
            self.assertEqual(cache["hits"], 1)

    def test_short_dictation(self):
        self.assertEqual([worker.short_frames(32000*n, "id", "ja") for n in (1,3,5,9,11,31)],
                         [800,1000,1200,1600,None,None])
        self.assertIsNone(worker.short_frames(32000, "", "ja"))
        self.assertIsNone(worker.short_frames(32000, "id", "en"))
        value = SimpleNamespace(text="お願いします", tokens=[1,2], avg_logprob=-0.2,
                                no_speech_prob=0.02, compression_ratio=1)
        self.assertTrue(worker.reliable_short(value, 30))
        for key, bad in [("text", ""), ("tokens", [1]*30), ("avg_logprob", -0.9),
                         ("no_speech_prob", 0.8), ("text", "お願いします"*3), ("compression_ratio", 2.6)]:
            self.assertFalse(worker.reliable_short(SimpleNamespace(**{**vars(value), key: bad}), 30))

    def test_short_context_restored(self):
        @dataclass
        class Options:
            sample_len: int = 224

        class Array:
            def __init__(self, n):
                self.shape = (n,)

            def __getitem__(self, index):
                return Array(index.stop)

        position = Array(1500)
        model = SimpleNamespace(encoder=SimpleNamespace(_positional_embedding=position))
        seen = []

        def fail(model, segment, options):
            seen.append((model.encoder._positional_embedding.shape, segment.shape))
            raise ValueError("retry")

        args = (model, Array(3000), Options(), 800, worker.Gate())
        self.assertIsNone(worker.short_decode(fail, *args))
        self.assertEqual(seen, [((400,), (800,))])
        self.assertIs(model.encoder._positional_embedding, position)

        def cancel(*args):
            raise InterruptedError()

        with self.assertRaises(InterruptedError):
            worker.short_decode(cancel, *args)
        self.assertIs(model.encoder._positional_embedding, position)

    def test_routes(self):
        for path in ("/cancel", "/inference", "/health"):
            self.assertFalse(worker.allowed(path, "/secret", {}, path))
            self.assertFalse(worker.allowed("/secret"+path, "/secret", {"Origin": ""}, path))
            self.assertTrue(worker.allowed("/secret"+path, "/secret", {}, path))


if __name__ == "__main__":
    unittest.main()
