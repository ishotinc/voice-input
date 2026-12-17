"""Private loopback ASR worker; one model, serialized requests, no speech logs/files."""
import argparse
import re
import hashlib
import threading
import time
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
    draft = fields.get("draft", b"")[:2400].decode("utf-8", errors="ignore")[:600]
    return frames, fields.get("language", b"ja").decode(), fields.get("prompt", b"").decode()[:2000], draft


def allowed(path, prefix, headers, route):
    return path == prefix + route and "Origin" not in headers


SHORT_SILENCE_LIMIT = 0.4


class RetryFullContext(Exception):
    """A shortened pass cannot satisfy the existing silence guard."""


def extend_candidate(previous, preview, suffix=False):
    """Align a late suggestion without replacing a longer, verified beginning."""
    if not previous:
        return "" if suffix else preview[:600]
    if not preview:
        return previous
    # A partial last word, punctuation or a name may have changed. Keep the
    # original spelling through an unambiguous common phrase. This is
    # only a proposal: every token is still checked on the actual audio.
    def chars(s):
        return [(i, c) for i, c in enumerate(s) if c.isalnum()]
    old, new = chars(previous), chars(preview)
    left = "".join(c for _, c in old)
    right = "".join(c for _, c in new)
    # A preview may omit words across a 7.5 s boundary. For a fresh,
    # continuous suffix, align BEFORE the gap instead of after it.
    ends = (range(max(5, len(left)-28), len(left)+1) if suffix
            else range(len(left), max(0, len(left)-18), -1))
    for end in ends:
        for width in (12, 8, 5):
            if end < width:
                continue
            key = left[end-width:end]
            if left.count(key) != 1 or right.count(key) != 1:
                continue
            pos = right.index(key) + width
            if not suffix and abs(pos-end) > 16:
                continue
            if len(right)-pos <= len(left)-end:
                return previous
            prefix = previous[:old[end-1][0]+1]
            extra = preview[new[pos-1][0]+1:]
            # Match the punctuation style of this window for faster verification.
            if len(previous) >= 40 and not any(c in previous for c in "。、"):
                extra = extra.translate(str.maketrans("", "", "。、"))
            return (prefix + extra)[:600]
    return previous if suffix or len(previous) >= len(preview) else preview[:600]


class Gate:
    """One persistent MLX thread. Cancellation can arrive before the upload."""
    def __init__(self):
        self.lock = threading.Lock()
        self.cancelled = deque(maxlen=256)
        self.active = ""
        self.pending = {}
        self.probe = None
        self.recording = ""
        self.window = None
        self.checked = None
        self.late_hint = ""
        self.tail_hint = None
        self.pool = ThreadPoolExecutor(max_workers=1)

    def offer_hint(self, recording, text, index=0, suffix=False):
        with self.lock:
            if recording and recording == self.recording:
                if index > 0 or suffix:
                    self.tail_hint = (index, text[:600], suffix)
                else:
                    self.late_hint = text[:600]

    def take_tail(self, index, previous=""):
        with self.lock:
            if self.tail_hint is None or self.tail_hint[0] != index:
                return ""
            _, text, suffix = self.tail_hint
            self.tail_hint = None
        return extend_candidate(previous or "", text, suffix)

    def take_hint(self):
        with self.lock:
            text, self.late_hint = self.late_hint, ""
            return text

    def cancel(self, job):
        if job:
            with self.lock:
                self.cancelled.append(job)

    def recheck(self, job, recording, validate):
        with self.lock:
            if job and job == self.active and recording and recording == self.recording:
                self.probe = (object(), recording, validate)

    def check(self):
        if not self.active:
            return
        with self.lock:
            if self.active in self.cancelled:
                raise InterruptedError()
            if self.pending:
                ticket = next(iter(self.pending))
                recording, validate = self.pending[ticket]
            elif self.probe and self.window is not None:
                ticket, recording, validate = self.probe
                self.probe = None
            else:
                return
        if self.checked == (ticket, self.window):
            return
        # Only the MLX thread may touch model inputs. Never hold the cancel
        # lock while calculating the normalized final window.
        if not recording or recording != self.recording:
            raise InterruptedError()
        if self.window is not None:
            if not validate(self.window):
                raise InterruptedError()
            self.checked = (ticket, self.window)

    def run(self, job, work, recording="", validate=None):
        ticket = object()
        if not job and validate is not None:
            with self.lock:
                self.pending[ticket] = (recording, validate)

        def execute():
            with self.lock:
                self.pending.pop(ticket, None)
                self.active = job
                self.recording = recording
            self.window = self.checked = None
            try:
                self.check()
                value = work()
                self.check()
                return value
            finally:
                with self.lock:
                    self.active = self.recording = self.late_hint = ""
                    self.tail_hint = None
                    self.probe = None
                self.window = self.checked = None
        try:
            return self.pool.submit(execute).result()
        finally:
            with self.lock:
                self.pending.pop(ticket, None)


def window_digest(segment):
    import numpy as np
    return hashlib.sha256(np.asarray(segment).tobytes()).digest()


def short_frames(size, session, language):
    # Only interactive Japanese dictation. Leave six or more seconds of
    # padding after ALL recorded samples, including any trailing silence.
    if session and language == "ja" and size:
        for seconds in (2, 4, 6, 10):
            if size <= seconds * 32000:
                return (seconds + 6) * 100
        if size <= 16 * 32000:
            return ((size + 31999) // 32000 + 6) * 100


def tail_frames(size, index, session, language, rejected=None):
    # Only the remaining partial window can have synthetic right padding.
    if index != size // 960000 or index == rejected:
        return None
    return short_frames(size % 960000, session, language)


def reliable_short(value, limit):
    return (bool(value.text.strip()) and 0 < len(value.tokens) < limit - 1
            and value.avg_logprob >= -0.55 and value.no_speech_prob < SHORT_SILENCE_LIMIT
            and value.compression_ratio < 2 and not re.search(r"(.{2,})\1\1", value.text))


def short_decode(decode, model, segment, options, frames, gate, cache=None):
    from dataclasses import replace
    position = getattr(model.encoder, "_positional_embedding", None)
    if position is None or position.shape[0] != 1500 or segment.shape[0] != 3000:
        return None
    limit = (frames // 100 - 6) * 12 + 12
    # Gate serializes the model. Always restore its full context, including
    # on cancellation. Never pass shortened features into a full retry.
    try:
        model.encoder._positional_embedding = position[:frames // 2]
        if cache is not None:
            cache["testing_short"] = True
        value = decode(model, segment[:frames], replace(options, sample_len=limit))
        gate.check()
        if reliable_short(value, limit):
            return value
        # An uncertain tail is never a final result. The full-context retry
        # may verify the tentative tokens using fresh features and scores.
        if (cache and cache["index"] > 0 and value.avg_logprob >= -0.55
                and len(value.text.strip()) > len(cache.get("draft", ""))):
            cache["draft"] = value.text.strip()[:600]
    except RetryFullContext:
        gate.check()
    except InterruptedError:
        raise
    except Exception:
        gate.check()
    finally:
        if cache is not None:
            cache.pop("testing_short", None)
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

    def remember_tail(value, index):
        # The incomplete window is never a cache hit. Retain only a suggestion
        # for the same recording, to verify against the next, longer audio.
        if (gate.active and cache.get("interactive") and index > 0
                and index == cache["complete"] and value.text.strip()):
            cache["rolling"] = (index, value.text.strip()[:600])

    def advance_hint(value):
        cache["preceding"] = getattr(value, "text", "")
        if cache.get("draft"):
            cache["draft"] = following_hint(cache["draft"], cache["preceding"])

    def cached_decode(model, segment, options):
        gate.check()
        if options.temperature == 0:
            cache["current_index"] = cache["index"]
            index, suggestion = cache.get("rolling", (-1, ""))
            if index == cache["index"]:
                cache["draft"] = extend_candidate(suggestion, cache.get("draft", ""))
            frames = tail_frames(cache.get("size", 0), cache["index"], cache["session"],
                                 cache.get("language", ""), cache.get("rejected"))
            if frames:
                gate.window = None
                quick = short_decode(decode, model, segment, options, frames, gate, cache)
                if quick is not None:
                    cache["used_short"] = frames
                    remember_tail(quick, cache["index"])
                    return quick
                # If this tail already needed full context during recording,
                # skip the failed shortcut on subsequent passes of this window.
                if cache["index"] > 0:
                    cache["rejected"] = cache["index"]
                    if gate.active.startswith("review-") and cache.get("draft"):
                        # This request is only for drafting. Save the candidate
                        # for verification, never return it as a transcription.
                        cache["rolling"] = (cache["index"], cache["draft"])
                        raise InterruptedError()
        # Hash exactly what the encoder sees after global mel normalization.
        # Keep transcribe's fallback/skip logic but avoid encoding identical
        # audio again when only the sampling temperature changes.
        digest = window_digest(segment)
        key = (digest, repr(options))
        if options.temperature == 0:
            cache["index"] += 1
            cache["features"] = None
        if gate.active:
            gate.window = (cache["index"], digest)
            gate.check()
        if key in cache["windows"]:
            value = cache["windows"][key]
            if options.temperature == 0:
                cache["hits"] += 1
                advance_hint(value)
            return value
        previous = cache["features"]
        audio = previous[1] if previous is not None and previous[0] == digest else segment
        value = decode(model, audio, options)
        gate.check()
        if options.temperature == 0:
            advance_hint(value)
            remember_tail(value, cache["index"] - 1)
        cache["features"] = (digest, value.audio_features)
        if cache["session"] and cache["index"] <= cache["complete"] and len(cache["windows"]) < 210:
            cache["windows"][key] = replace(value, audio_features=None)
        return value

    ResidualAttentionBlock.__call__ = checked_block
    DecodingTask._get_audio_features = checked_features
    Inference.logits = checked_logits
    Whisper.decode = cached_decode


def following_hint(hint, text):
    # Require a unique common ending before advancing to the next window.
    if not hint or not text:
        return ""
    for size in (12, 8, 4):
        if len(text) >= size:
            end = text[-size:]
            if hint.count(end) == 1:
                return hint.partition(end)[2]
    return ""


def locate(draft, history, guess):
    # Recover from punctuation, insertions or a different spelling.
    for size in (5, 3, 2):
        if len(history) < size:
            continue
        for i in sorted(range(max(size, guess-12), min(len(draft),guess+16)+1),
                        key=lambda x:abs(x-guess)):
            if draft[i-size:i] == history[-size:]:
                return i
    return None


def enable_drafts(gate, cache, mx):
    from mlx_whisper.decoding import DecodingTask
    from mlx_whisper.whisper import MultiHeadAttention
    original = DecodingTask._main_loop
    attention = MultiHeadAttention.qkv_attention

    # Whisper normally decodes one token with a cache. A block needs the
    # causal mask rows AFTER the cached prefix, including all prefix columns.
    class OffsetMask:
        def __init__(self, mask, offset):
            self.mask, self.offset = mask, offset

        def __getitem__(self, index):
            return self.mask[self.offset:self.offset+index[0].stop, :self.offset+index[1].stop]

    fused = getattr(getattr(mx, "fast", None), "scaled_dot_product_attention", None)

    def causal(self, q, k, v, mask=None):
        nonlocal fused
        # Encoder and cross attention use no mask. This worker never requests
        # word alignment, so no caller needs their full attention matrices.
        if fused is not None and mask is None and cache.get("interactive"):
            batch, steps, width = q.shape
            depth = width // self.n_head
            def heads(x):
                return x.reshape(batch, -1, self.n_head, depth).transpose(0, 2, 1, 3)
            try:
                out = fused(heads(q), heads(k), heads(v), scale=depth ** -0.5)
                return out.transpose(0, 2, 1, 3).reshape(batch, steps, width), None
            except InterruptedError:
                raise
            except (RuntimeError, ValueError, TypeError):
                fused = None
        if mask is not None and k.shape[1] > q.shape[1] > 1:
            mask = OffsetMask(mask, k.shape[1]-q.shape[1])
        return attention(self, q, k, v, mask)

    def loop(task, features, initial):
        hint = cache.get("draft")
        index = cache.get("current_index", 0)
        tail = None
        # A first window beyond the short-pass limit can also get a fresh
        # local proposal while the full encoder runs. Never wait for it.
        first = not gate.active and 16 * 32000 < cache.get("size", 0) < 960000
        if (index or first) and cache.get("interactive") and task.options.temperature == 0:
            # The encoder is lazy. Finish its required work before choosing
            # proposals, so on-device dictation can supply a tail concurrently.
            mx.eval(features)
            tail = gate.take_tail(index, hint)
            if tail:
                hint = cache["draft"] = tail

        def latest():
            if not cache.get("interactive"):
                return ""
            late = gate.take_hint()
            if late and cache.get("current_index", 0):
                late = following_hint(late, cache.get("preceding", ""))
            return late
        late = latest()
        if not tail and late and len(late) > len(hint or ""):
            hint = cache["draft"] = late
        if (not hint or task.options.temperature != 0
                or initial.shape[0] != 1 or not task.options.without_timestamps):
            return original(task, features, initial)
        try:
            proposal = task.tokenizer.encode(hint)
        except (ValueError, TypeError):
            return original(task, features, initial)
        from mlx_whisper.decoding import GreedyDecoder, SuppressBlank, SuppressTokens
        if (type(task.decoder) is not GreedyDecoder or task.tokenizer.no_speech is None or
                any(type(f) not in (SuppressBlank, SuppressTokens) for f in task.logit_filters)):
            return original(task, features, initial)

        def decode_blocks():
            nonlocal proposal
            # Each row predicts the next token given the proposed prefix. Only
            # commit rows up to and including the first differing prediction.
            cursor = misses = 0
            history = []
            total = mx.zeros(1)
            pending = initial
            eot = task.tokenizer.eot
            limit = min(task.sample_len, task.n_ctx - initial.shape[1] + 1)
            while len(history) < limit:
                gate.check()
                # A late tail never modifies previous tokens or the prompt.
                late = latest()
                if late and len(late) > len(cache["draft"]) and late.startswith(cache["draft"]):
                    updated = task.tokenizer.encode(late)
                    if updated[:cursor] == proposal[:cursor]:
                        proposal = updated
                        cache["draft"] = late
                count = min(0 if misses >= 2 else 6 if misses else 32,
                            limit - len(history) - 1, max(0, len(proposal) - cursor))
                block = proposal[cursor:cursor + count]
                inputs = pending
                if block:
                    inputs = mx.concatenate([pending, mx.array([block], dtype=initial.dtype)], axis=1)
                raw = task.inference.logits(inputs, features)
                if not history:
                    silence = mx.softmax(raw[:, task.sot_index], axis=-1)[:, task.tokenizer.no_speech]
                scores = raw[0, pending.shape[1]-1:]
                for rule in task.logit_filters:
                    if type(rule) is SuppressBlank:
                        if not history:
                            scores = mx.concatenate([scores[:1] + rule.mask, scores[1:]])
                    else:
                        scores = scores + rule.mask
                best = mx.argmax(scores, axis=1)
                probs = scores[mx.arange(count + 1), best] - mx.logsumexp(scores, axis=1)
                mx.async_eval(best, probs)
                # This probability is fixed by the start token. A shortened
                # final pass over the limit cannot be accepted. Background
                # reviews still need its draft for a later verification.
                if (not history and cache.get("testing_short") and not gate.active
                        and silence.item() >= SHORT_SILENCE_LIMIT):
                    raise RetryFullContext()
                choices = best.tolist()
                used = 0
                while used < count and choices[used] != eot and choices[used] == block[used]:
                    used += 1
                cache["verified"] += used
                history.extend(choices[:used + 1])
                total = total + mx.sum(probs[:used + 1])
                if history[-1] == eot or len(history) >= limit:
                    break
                if used < count:
                    length = initial.shape[1] + len(history) - 1
                    task.inference.kv_cache = [
                        ((k[:, :length], v[:, :length]), cross)
                        for (k, v), cross in task.inference.kv_cache]
                    misses = misses + 1 if used < 2 else 0
                cursor += used + 1
                match = locate(proposal, history, cursor)
                if match is not None:
                    cursor = match
                    misses = 0
                pending = mx.array([[history[-1]]], dtype=initial.dtype)
            tokens = mx.concatenate([initial, mx.array([history], dtype=initial.dtype)], axis=1)
            return tokens, total, silence

        try:
            return decode_blocks()
        except (RetryFullContext, InterruptedError):
            raise
        except Exception:
            gate.check()
            cache["draft"] = ""
            cache["verified"] = 0
            task.inference.reset()
            task.decoder.reset()
            return original(task, features, initial)

    MultiHeadAttention.qkv_attention = causal
    DecodingTask._main_loop = loop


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
    enable_drafts(gate, cache, mx)

    def recognize(pcm, language="ja", prompt="", session="", full=False):
        if session != cache["session"]:
            cache["windows"].clear()
            cache.pop("rolling", None)
            cache.pop("rejected", None)
        cache.update(interactive=bool(session and language == "ja"), verified=0,
                     size=len(pcm), language=language, used_short=0,
                     session=session, complete=len(pcm) // 960000, index=0, hits=0, features=None)
        clips = [0, 30 * (len(pcm) // 960000)] if full else [0]
        audio = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0
        result = mlx_whisper.transcribe(audio, path_or_hf_repo=args.model,
            clip_timestamps=clips, language=language, initial_prompt=prompt or None, temperature=(0.0, 0.2, 0.4),
            condition_on_previous_text=False, without_timestamps=True, verbose=None)
        mx.synchronize()
        cache["features"] = None
        return {"verified": str(cache["verified"]), "text": result["text"].strip(), "short": str(cache["used_short"]), "reused": str(cache["hits"])}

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
            if allowed(self.path, args.prefix, self.headers, "/hint"):
                try:
                    self.connection.settimeout(1)
                    length = int(self.headers.get("Content-Length", "0"))
                    if not 0 < length <= 2400:
                        raise ValueError("size")
                    data = self.rfile.read(length)
                    if len(data) != length:
                        raise ValueError("truncated")
                    index = int(self.headers.get("X-Tail-Index", "0"))
                    if not 0 <= index <= 68:
                        raise ValueError("index")
                    gate.offer_hint(self.headers.get("X-Recording", ""), data.decode("utf-8"), index,
                                    self.headers.get("X-Tail-Suffix") == "1")
                    self.answer(200, {})
                except (ValueError, OSError):
                    self.answer(400, {})
                return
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
                pcm, language, prompt, draft = decode_request(self.headers.get("Content-Type", ""), body)
                session = self.headers.get("X-Recording", "")
                full = self.headers.get("X-Windows") == "full"
                queued = time.monotonic()
                mel = None
                reason = "none"

                def validate(window):
                    nonlocal mel, reason
                    from mlx_whisper.audio import log_mel_spectrogram, N_SAMPLES, N_FRAMES
                    index, original = window
                    if "settings" not in cache:
                        return True
                    if cache["settings"] != (language, prompt) or len(pcm) < index * 2 * N_SAMPLES:
                        reason = "settings"
                        return False
                    try:
                        if mel is None:
                            audio = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0
                            mel = log_mel_spectrogram(audio, n_mels=128, padding=N_SAMPLES)
                        start = (index - 1) * N_FRAMES
                        same = original == window_digest(mel[start:start + N_FRAMES].astype(mx.float16))
                        reason = "match" if same else "changed"
                        return same
                    except Exception:
                        reason = "invalid"
                        return False

                if self.headers.get("X-Windows") == "check":
                    gate.recheck(job, session, validate)
                    self.answer(200, {"text": ""})
                    return

                def work():
                    nonlocal mel
                    mel = None
                    wait = time.monotonic() - queued
                    cache["draft"] = draft if session and language == "ja" and len(pcm) >= 96000 else ""
                    cache["settings"] = (language, prompt)
                    try:
                        result = recognize(pcm, language, prompt, session, full)
                    finally:
                        cache.pop("draft", None)
                        cache.pop("settings", None)
                        cache.pop("preceding", None)
                        if not job:
                            cache.pop("rolling", None)
                            cache.pop("rejected", None)
                        cache["features"] = None
                    result.update(wait=f"{wait:.2f}", check=reason)
                    return result

                try:
                    result = gate.run(job, work, session, validate if not job else None)
                except InterruptedError:
                    self.answer(409, {"error": "superseded"})
                    return
                self.answer(200, result)
            except Exception:
                self.answer(500, {"error": "recognition failed"})

    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
