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
    def test_draft_sync(self):
        self.assertEqual(worker.locate([8,3,4,5], [1,3,4], 2), 3)
        self.assertEqual(worker.locate([1,2,3,1,2], [1,2], 4), 5)
        self.assertIsNone(worker.locate([1,2], [3,4], 1))
        self.assertIsNone(worker.locate([], [], 0))

    def test_reject_wrong_draft_and_restore_cache(self):
        try:
            import numpy as np
        except ImportError:
            self.skipTest("requires numpy in the MLX runtime")
        calls = []
        truth = [1,2,9,8,7,12,13,14,15,16,17,19]
        class Inference:
            kv_cache = None
            def logits(self, tokens, audio):
                prefix = np.empty((1, 0)) if self.kv_cache is None else self.kv_cache[0][0][0]
                calls.append(prefix.tolist()[0])
                keys = np.concatenate([prefix, tokens], axis=1)
                self.kv_cache = [((keys, keys), None)]
                scores = np.zeros((1, tokens.shape[1], 20))
                for i in range(tokens.shape[1]):
                    scores[0, i, (truth + [0]*32)[prefix.shape[1]+i]] = 10
                return scores

        class GreedyDecoder:
            pass

        class Task:
            n_ctx = 448
            sample_len = 224
            sot_index = 0
            options = SimpleNamespace(temperature=0, without_timestamps=True)
            tokenizer = SimpleNamespace(encode=lambda text: [1,2,3,4,5,6,12,13,14,15,16,17], eot=19, no_speech=0)
            inference = Inference()
            decoder = GreedyDecoder()
            logit_filters = []
            def _main_loop(self, *args):
                raise AssertionError("unexpected fallback")

        modules = {
            "mlx_whisper.whisper": SimpleNamespace(MultiHeadAttention=type("Attention", (), {"qkv_attention": None})),
            "mlx_whisper.decoding": SimpleNamespace(DecodingTask=Task, GreedyDecoder=GreedyDecoder,
                                                    SuppressBlank=None, SuppressTokens=None),
        }
        cache = dict(draft="test", index=1, verified=0)
        with patch.dict(sys.modules, modules), patch.multiple(
                np, create=True, async_eval=lambda *args: None,
                softmax=lambda x,axis: np.exp(x)/np.exp(x).sum(axis=axis,keepdims=True),
                logsumexp=lambda x,axis: np.log(np.exp(x).sum(axis=axis))):
            worker.enable_drafts(worker.Gate(), cache, np)
            result, total, silence = Task()._main_loop(None, np.array([[0]]))
            # When silence already disqualifies a shortened pass, abandon
            # just that pass after the first prediction. Never skip a full pass.
            Task.tokenizer.no_speech = 1
            Task.inference = Inference()
            cache["testing_short"] = True
            before = len(calls)
            with self.assertRaises(worker.RetryFullContext):
                Task()._main_loop(None, np.array([[0]]))
            self.assertEqual(len(calls), before + 1)
            cache.pop("testing_short")
            Task.inference = Inference()
            restored, _, _ = Task()._main_loop(None, np.array([[0]]))
            self.assertEqual(restored.tolist(), [[0]+truth])

        self.assertEqual(result.tolist(), [[0]+truth])
        self.assertAlmostEqual(float(total[0]), -len(truth)*np.log(1+19*np.exp(-10)), places=5)
        self.assertLess(silence[0], 0.001)
        self.assertEqual(cache["verified"], 12)
        self.assertEqual(calls[1], [0,1,2])
        self.assertEqual(calls[-1], [0,1,2,9,8,7,12])

    def test_realign_after_window(self):
        self.assertEqual(worker.following_hint("最初の予定について。次の議題です", "最初の予定について"), "。次の議題です")
        self.assertEqual(worker.following_hint("別の話", "最初の予定について"), "")
        self.assertEqual(worker.following_hint("同じ言葉同じ言葉", "同じ言葉"), "")

    def test_late_hint_isolation(self):
        gate = worker.Gate()
        def check():
            gate.offer_hint("other", "別の録音")
            self.assertEqual(gate.take_hint(), "")
            gate.offer_hint("one", "長い文" * 300)
            self.assertEqual(len(gate.take_hint()), 600)
            self.assertEqual(gate.take_hint(), "")
            gate.offer_hint("one", "未使用")
        gate.run("", check, "one")
        self.assertEqual(gate.take_hint(), "")
        gate.offer_hint("one", "終了後")
        self.assertEqual(gate.take_hint(), "")

    def test_suffix_recovers_missing_boundary(self):
        gate = worker.Gate()
        def run():
            before = "明日は早く出ます荷物が多い方は写真を撮ったら"
            tail = "荷物が多い方は駅で預けます写真を撮ったら帰ります"
            gate.offer_hint("one", tail, 1, True)
            self.assertEqual(gate.take_tail(1, before), "明日は早く出ます" + tail)
            gate.offer_hint("one", "無関係の言葉です", 0, True)
            self.assertEqual(gate.take_tail(0, before), before)
            gate.offer_hint("one", tail, 2, True)
            self.assertEqual(gate.take_tail(2), "")
        gate.run("", run, "one")

    def test_tail_hint_is_scoped(self):
        gate = worker.Gate()
        def run():
            gate.offer_hint("other", "別録音", 2)
            self.assertEqual(gate.take_tail(2), "")
            gate.offer_hint("one", "末尾", 2)
            gate.offer_hint("one", "全文")
            self.assertEqual(gate.take_tail(1), "")
            self.assertEqual(gate.take_hint(), "全文")
            self.assertEqual(gate.take_tail(2), "末尾")
            self.assertEqual(gate.take_tail(2), "")
            gate.offer_hint("one", "破棄", 1)
        gate.run("", run, "one")
        self.assertEqual(gate.take_tail(1), "")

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

    def test_final_can_interrupt_only_obsolete_work(self):
        for same, keep in [(True, True), (True, False), (False, True)]:
            gate = worker.Gate()
            started = threading.Event()
            seen = []
            def speculative():
                gate.window = (1, b"old")
                started.set()
                for _ in range(2000):
                    gate.check()
                    if seen:
                        return "kept"
                    threading.Event().wait(0.001)
                return "timeout"
            def run():
                try:
                    seen.append(gate.run("early", speculative, recording="a"))
                except InterruptedError:
                    seen.append("discarded")
            t = threading.Thread(target=run)
            t.start()
            self.assertTrue(started.wait(1))
            def valid(window):
                seen.append(window)
                return keep
            self.assertEqual(gate.run("", lambda: "final", recording="a" if same else "b", validate=valid), "final")
            t.join()
            self.assertEqual(seen[-1], "kept" if same and keep else "discarded")
            self.assertEqual(seen.count((1, b"old")), int(same))

    def test_recheck_while_recording(self):
        gate = worker.Gate()
        def run():
            gate.window = (1, b"old")
            gate.recheck("other", "a", lambda _: False)
            gate.check()
            gate.recheck("job", "a", lambda _: True)
            gate.check()
            gate.recheck("job", "a", lambda _: False)
            gate.check()
        with self.assertRaises(InterruptedError):
            gate.run("job", run, recording="a")
        self.assertIsNone(gate.probe)

    def test_exact_window_and_temperature_fallback(self):
        @dataclass
        class Result:
            audio_features: bytes
            text: str = "候補"

        calls = []
        hints = []
        class Model:
            def decode(self, segment, options):
                calls.append(segment)
                hints.append(cache.get("draft"))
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
            gate = worker.Gate()
            worker.install_hooks(gate, cache)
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

            cache.update(index=1, interactive=True, draft="")
            gate.run("review", lambda: model.decode(b"partial", zero), recording="one")
            self.assertEqual(cache["rolling"], (1, "候補"))
            cache.update(index=1, draft="")
            model.decode(b"longer", zero)
            self.assertEqual(hints[-1], "候補")
            self.assertEqual(calls[-1], b"longer")
            cache.update(index=2, draft="")
            model.decode(b"next-window", zero)
            self.assertEqual(hints[-1], "")

            # A review may prepare a candidate but cannot deliver it to
            # finish(). The next final request must decode the updated input.
            cache.update(index=1, size=36*32000, language="ja", draft="先行候補です")
            with patch.object(worker, "short_decode", return_value=None):
                with self.assertRaises(InterruptedError):
                    gate.run("review-test", lambda: model.decode(b"review", zero), recording="one")
                self.assertEqual(cache["rejected"], 1)
                self.assertNotIn(b"review", calls)
                cache.update(index=1, size=39*32000, draft="")
                final = gate.run("", lambda: model.decode(b"final", zero), recording="one")
                self.assertEqual(hints[-1], "先行候補です")
                self.assertEqual(calls[-1], b"final")
                self.assertEqual(final.text, "候補")

    def test_only_shorten_last_partial_window(self):
        for seconds, index, frames in [(45, 0, None), (45, 1, 2100), (70, 1, None),
                                       (70, 2, 1600), (60, 2, None), (59, 1, None)]:
            self.assertEqual(worker.tail_frames(seconds * 32000, index, "id", "ja"), frames)
        self.assertIsNone(worker.tail_frames(45 * 32000, 1, "", "ja"))
        self.assertIsNone(worker.tail_frames(45 * 32000, 1, "id", "ja", rejected=1))
        self.assertEqual(worker.tail_frames(70 * 32000, 2, "id", "ja", rejected=1), 1600)

    def test_short_dictation(self):
        self.assertEqual([worker.short_frames(32000*n, "id", "ja") for n in (1,3,5,9,11,31)],
                         [800,1000,1200,1600,1700,None])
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
        state = {}
        self.assertIsNone(worker.short_decode(fail, *args, cache=state))
        self.assertNotIn("testing_short", state)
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
