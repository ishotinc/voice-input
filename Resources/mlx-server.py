"""Private loopback ASR worker; one model, serialized requests, no speech logs/files."""
import argparse
import re
import hashlib
import threading
from collections import deque
from concurrent.futures import ThreadPoolExecutor
import io
import json
import wave
from email.parser import BytesParser
from email.policy import default
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def decode_request(content_type, body):
    message = BytesParser(policy=default).parsebytes(
        b"Content-Type: " + content_type.encode("ascii") + b"\r\nMIME-Version: 1.0\r\n\r\n" + body)
    if not message.is_multipart():
        raise ValueError("multipart required")
    fields = {}
    for part in message.iter_parts():
        name = part.get_param("name", header="content-disposition")
        if not name or name in fields:
            raise ValueError("duplicate or missing field")
        fields[name] = part.get_payload(decode=True)
    with wave.open(io.BytesIO(fields["file"])) as audio:
        if (audio.getnchannels(), audio.getframerate(), audio.getsampwidth()) != (1, 16000, 2):
            raise ValueError("expected mono 16 kHz PCM16")
        frames = audio.readframes(audio.getnframes())
    if not frames or len(frames) % 2:
        raise ValueError("empty or invalid PCM")
    return frames, fields.get("language", b"ja").decode(), fields.get("prompt", b"").decode()[:2000]


def allowed(path, prefix, headers, route):
    return path == prefix + route and "Origin" not in headers


class Gate:
    """One persistent MLX thread. Cancellation can arrive before the upload."""
    def __init__(self):
        self.lock = threading.Lock()
        self.cancelled = deque(maxlen=256)
        self.active = ""
        self.pool = ThreadPoolExecutor(max_workers=1)

    def cancel(self, job):
        if job:
            with self.lock:
                self.cancelled.append(job)

    def check(self):
        with self.lock:
            if self.active and self.active in self.cancelled:
                raise InterruptedError()

    def run(self, job, work):
        def execute():
            self.active = job
            try:
                self.check()
                value = work()
                self.check()
                return value
            finally:
                self.active = ""
        return self.pool.submit(execute).result()


def short_frames(size, session, language):
    # Only interactive Japanese dictation. Leave six or more seconds of
    # padding after ALL recorded samples, including any trailing silence.
    if session and language == "ja" and size:
        for seconds in (2, 4, 6, 10):
            if size <= seconds * 32000:
                return (seconds + 6) * 100


def reliable_short(value, limit):
    return (bool(value.text.strip()) and 0 < len(value.tokens) < limit - 1
            and value.avg_logprob >= -0.55 and value.no_speech_prob < 0.4
            and value.compression_ratio < 2 and not re.search(r"(.{2,})\1\1", value.text))


def short_decode(decode, model, segment, options, frames, gate):
    from dataclasses import replace
    position = getattr(model.encoder, "_positional_embedding", None)
    if position is None or position.shape[0] != 1500 or segment.shape[0] != 3000:
        return None
    limit = (frames // 100 - 6) * 12 + 12
    # Gate serializes the model. Always restore its full context, including
    # on cancellation. Never pass shortened features into a full retry.
    try:
        model.encoder._positional_embedding = position[:frames // 2]
        value = decode(model, segment[:frames], replace(options, sample_len=limit))
        gate.check()
        if reliable_short(value, limit):
            return value
    except InterruptedError:
        raise
    except Exception:
        gate.check()
    finally:
        model.encoder._positional_embedding = position
    return None


def install_hooks(gate, cache):
    # Keep transcribe's tokenizer, silence decisions and fallback loop unchanged.
    from mlx_whisper.decoding import DecodingTask, Inference
    from mlx_whisper.whisper import Whisper, ResidualAttentionBlock
    import mlx.core as mx
    from dataclasses import replace
    import numpy as np

    block = ResidualAttentionBlock.__call__
    features = DecodingTask._get_audio_features
    logits = Inference.logits
    decode = Whisper.decode

    def checked_features(*args, **kwargs):
        gate.check()
        gate.encoder_layer = 0
        try:
            value = features(*args, **kwargs)
        finally:
            gate.encoder_layer = None
        gate.check()
        return value

    def checked_block(*args, **kwargs):
        result = block(*args, **kwargs)
        # MLX is lazy. Bound speculative GPU work already submitted on cancel.
        if gate.active and getattr(gate, "encoder_layer", None) is not None:
            gate.encoder_layer += 1
            if gate.encoder_layer % 4 == 0:
                mx.eval(result[0])
                gate.check()
        return result

    def checked_logits(*args, **kwargs):
        gate.check()
        return logits(*args, **kwargs)

    def cached_decode(model, segment, options):
        gate.check()
        if cache.get("short") and options.temperature == 0:
            quick = short_decode(decode, model, segment, options, cache["short"], gate)
            if quick is not None:
                cache["used_short"] = cache["short"]
                return quick
        # Hash exactly what the encoder sees after global mel normalization.
        # Keep transcribe's fallback/skip logic but avoid encoding identical
        # audio again when only the sampling temperature changes.
        digest = hashlib.sha256(np.asarray(segment).tobytes()).digest()
        key = (digest, repr(options))
        if options.temperature == 0:
            cache["index"] += 1
            cache["features"] = None
        if key in cache["windows"]:
            if options.temperature == 0:
                cache["hits"] += 1
            return cache["windows"][key]
        previous = cache["features"]
        audio = previous[1] if previous is not None and previous[0] == digest else segment
        value = decode(model, audio, options)
        gate.check()
        cache["features"] = (digest, value.audio_features)
        if cache["session"] and cache["index"] <= cache["complete"] and len(cache["windows"]) < 210:
            cache["windows"][key] = replace(value, audio_features=None)
        return value

    ResidualAttentionBlock.__call__ = checked_block
    DecodingTask._get_audio_features = checked_features
    Inference.logits = checked_logits
    Whisper.decode = cached_decode


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--prefix", required=True)
    parser.add_argument("--model", required=True)
    args = parser.parse_args()
    if not Path(args.model).is_dir():
        raise ValueError("local model missing")
    import numpy as np
    import mlx.core as mx
    import mlx_whisper
    if not mx.metal.is_available():
        raise RuntimeError("Metal unavailable")

    gate = Gate()
    cache = dict(session="", windows={})
    install_hooks(gate, cache)

    def recognize(pcm, language="ja", prompt="", session="", full=False):
        if session != cache["session"]:
            cache["windows"].clear()
        cache.update(short=short_frames(len(pcm), session, language), used_short=0,
                     session=session, complete=len(pcm) // 960000, index=0, hits=0, features=None)
        clips = [0, 30 * (len(pcm) // 960000)] if full else [0]
        audio = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0
        result = mlx_whisper.transcribe(audio, path_or_hf_repo=args.model,
            clip_timestamps=clips, language=language, initial_prompt=prompt or None, temperature=(0.0, 0.2, 0.4),
            condition_on_previous_text=False, without_timestamps=True, verbose=None)
        mx.synchronize()
        cache["features"] = None
        return {"text": result["text"].strip(), "short": str(cache["used_short"]), "reused": str(cache["hits"])}

    # Compile/load before health reports ready, rather than during the first dictation.
    gate.run("", lambda: recognize(bytes(16000 * 2)))

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *unused):
            pass

        def answer(self, code, value):
            payload = json.dumps(value, ensure_ascii=False).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(payload)

        def do_GET(self):
            if allowed(self.path, args.prefix, self.headers, "/health"):
                self.answer(200, {"status": "ok"})
            else:
                self.answer(404, {})

        def do_POST(self):
            job = self.headers.get("X-Early-Job", "")
            if allowed(self.path, args.prefix, self.headers, "/cancel"):
                gate.cancel(job)
                self.answer(200, {})
                return
            if not allowed(self.path, args.prefix, self.headers, "/inference"):
                self.answer(404, {})
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if not 0 < length <= 65_000_000:
                    raise ValueError("size")
                self.connection.settimeout(30)
                body = self.rfile.read(length)
                if len(body) != length:
                    raise ValueError("truncated")
                pcm, language, prompt = decode_request(self.headers.get("Content-Type", ""), body)
                session = self.headers.get("X-Recording", "")
                full = self.headers.get("X-Windows") == "full"
                result = gate.run(job, lambda: recognize(pcm, language, prompt, session, full))
                self.answer(200, result)
            except Exception:
                self.answer(500, {"error": "recognition failed"})

    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
