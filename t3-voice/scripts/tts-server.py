#!/usr/bin/env python3
"""Serve local neural speech synthesis (Qwen3-TTS or Sesame CSM-1B) over loopback."""

import argparse
import io
import json
import logging
import math
import os
import queue
import subprocess
import threading
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import numpy as np
import soundfile
from huggingface_hub import snapshot_download
from imageio_ffmpeg import get_ffmpeg_exe
from mlx_audio.tts.utils import MODEL_REMAPPING, load_model

# mlx-community/csm-1b-8bit uses model_type="sam" in config.json.
MODEL_REMAPPING.setdefault("sam", "sesame")

ENGINES = {
    "qwen3": {
        "label": "qwen3-tts",
        "model_id": "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-8bit",
        "revision": "41d3337e8b7f2843a75841595fc14e4b9a7a4b96",
        "cache": Path.home() / ".local/share/t3-voice/qwen3-cache",
        "allow_patterns": ["*.json", "*.safetensors", "*.txt"],
        "streaming_interval": 1.5,
    },
    "csm": {
        "label": "csm-1b",
        "model_id": "mlx-community/csm-1b-8bit",
        "revision": None,
        "cache": Path.home() / ".local/share/t3-voice/csm-cache",
        "allow_patterns": ["*.json", "*.safetensors", "*.txt", "*.model"],
        "streaming_interval": 0.5,
    },
}
DEFAULT_ENGINE = os.environ.get("T3_TTS_ENGINE", "qwen3").strip().lower() or "qwen3"
ACCENTS = {"en-us": "American", "en-gb": "British", "en-au": "Australian"}
STYLES = {
    "conversational": "Sound conversational and relaxed, with natural pauses and emphasis.",
    "calm": "Speak calmly and gently, with unhurried phrasing and soft emphasis.",
    "crisp": "Speak clearly and directly with precise diction and short, natural pauses.",
    "warm": "Sound warm and reassuring, with friendly inflection and gentle emphasis.",
}
DEFAULT_VOICE = "aiden"
CSM_VOICES = ["0", "1"]
CSM_VOICE_CACHE = Path.home() / ".local/share/t3-voice/csm-voices"
TRAILING_SILENCE_SECONDS = 0.25
MAX_BODY_BYTES = 64 * 1024


def resolve_csm_speaker(voice):
    if isinstance(voice, int):
        return max(0, voice)
    text = str(voice).strip().lower()
    if text.startswith("csm-"):
        text = text[4:]
    if text.isdigit():
        return int(text)
    return 0


def csm_voice_key(voice):
    cleaned = "".join(ch for ch in str(voice).strip().lower() if ch.isalnum() or ch in ("-", "_"))
    return cleaned or "default"


def load_csm_voice_ref(voice):
    key = csm_voice_key(voice)
    wav_path = CSM_VOICE_CACHE / f"{key}.wav"
    txt_path = CSM_VOICE_CACHE / f"{key}.txt"
    if wav_path.is_file() and txt_path.is_file():
        ref_text = txt_path.read_text(encoding="utf-8").strip()
        if ref_text:
            return str(wav_path), ref_text
    return None, None


def save_csm_voice_ref(voice, text, samples, sample_rate):
    if not samples.size or not text.strip():
        return
    key = csm_voice_key(voice)
    wav_path = CSM_VOICE_CACHE / f"{key}.wav"
    txt_path = CSM_VOICE_CACHE / f"{key}.txt"
    if wav_path.is_file() and txt_path.is_file():
        return
    CSM_VOICE_CACHE.mkdir(parents=True, exist_ok=True)
    # Keep reference clip short (~6s max) so CSM context stays fast.
    clipped = samples[: sample_rate * 6]
    soundfile.write(wav_path, clipped, sample_rate, format="WAV", subtype="PCM_16")
    txt_path.write_text(text.strip(), encoding="utf-8")


class SpeechServer(ThreadingHTTPServer):
    def __init__(self, port, engine, model, worker):
        self.worker = worker
        # Serialize inference while keeping health responsive during generation.
        self.inference_lock = threading.Lock()
        self._set_active_model(engine, model)
        super().__init__(("127.0.0.1", port), SpeechHandler)

    def _set_active_model(self, engine, model):
        self.engine = engine
        self.engine_cfg = ENGINES[engine]
        self.model = model
        self.sample_rate = int(getattr(model, "sample_rate", 24000))
        if engine == "qwen3":
            self.voices = model.get_supported_speakers()
        else:
            self.voices = list(CSM_VOICES)

    def ensure_engine(self, engine):
        if engine == self.engine:
            return
        # Drop previous model before loading the new one to keep unified memory bounded.
        self.model = None
        model = self.worker.submit(load_engine_model, engine, download=False).result()
        self._set_active_model(engine, model)


def _generate_results(engine, model, text, voice, accent, style, *, stream=False):
    if engine == "csm":
        speaker = resolve_csm_speaker(voice)
        kwargs = {"text": text, "speaker": speaker}
        ref_audio, ref_text = load_csm_voice_ref(voice)
        if ref_audio and ref_text:
            kwargs["ref_audio"] = ref_audio
            kwargs["ref_text"] = ref_text
        if stream:
            kwargs["stream"] = True
            kwargs["streaming_interval"] = ENGINES["csm"]["streaming_interval"]
        return model.generate(**kwargs)
    instruct = f"Use a natural {ACCENTS[accent]} English accent. {STYLES[style]}"
    kwargs = {"text": text, "voice": voice, "lang_code": "english", "instruct": instruct}
    if stream:
        kwargs["stream"] = True
        kwargs["streaming_interval"] = ENGINES["qwen3"]["streaming_interval"]
    return model.generate(**kwargs)


def synthesize(engine, model, text, voice, accent, style, speed):
    chunks = [
        np.asarray(result.audio, dtype=np.float32)
        for result in _generate_results(engine, model, text, voice, accent, style, stream=False)
        if result.samples
    ]
    if not chunks:
        raise ValueError("Synthesis returned no samples")
    samples = np.concatenate(chunks)
    sample_rate = int(getattr(model, "sample_rate", 24000))
    if engine == "csm":
        save_csm_voice_ref(voice, text, samples, sample_rate)
    wav = io.BytesIO()
    soundfile.write(wav, samples, sample_rate, format="WAV", subtype="PCM_16")
    if speed != 1.0:
        # Adjust tempo while preserving pitch.
        adjusted = subprocess.run(
            [get_ffmpeg_exe(), "-hide_banner", "-loglevel", "error", "-i", "pipe:0",
             "-af", f"atempo={speed}", "-f", "s16le", "pipe:1"],
            input=wav.getvalue(), capture_output=True, check=True, timeout=10,
        )
        samples = np.frombuffer(adjusted.stdout, dtype="<i2")
        if not samples.size:
            raise ValueError("Tempo adjustment returned no samples")
        wav.seek(0)
        wav.truncate()
        soundfile.write(wav, samples, sample_rate, format="WAV", subtype="PCM_16")
    return wav.getvalue()


def stream_pcm(engine, model, text, voice, accent, style, out_queue, cancel_event):
    sample_rate = int(getattr(model, "sample_rate", 24000))
    need_csm_ref = engine == "csm" and load_csm_voice_ref(voice)[0] is None
    captured = [] if need_csm_ref else None
    emitted = False
    try:
        for result in _generate_results(engine, model, text, voice, accent, style, stream=True):
            if cancel_event.is_set():
                break
            if not result.samples:
                continue
            audio = np.asarray(result.audio, dtype=np.float32)
            if captured is not None:
                captured.append(audio)
            pcm = np.clip(audio, -1.0, 1.0)
            pcm16 = (pcm * 32767.0).astype("<i2").tobytes()
            if pcm16:
                emitted = True
                out_queue.put(pcm16)
        if emitted and not cancel_event.is_set():
            # Pad trailing silence so streaming audio sinks drain the final syllable cleanly.
            silence_frames = int(sample_rate * TRAILING_SILENCE_SECONDS)
            if silence_frames > 0:
                out_queue.put(bytes(silence_frames * 2))
            if captured:
                save_csm_voice_ref(voice, text, np.concatenate(captured), sample_rate)
    except Exception as exc:
        out_queue.put(exc)
    finally:
        out_queue.put(None)


def load_engine_model(engine, *, download):
    cfg = ENGINES[engine]
    kwargs = {
        "cache_dir": cfg["cache"],
        "local_files_only": not download,
        "allow_patterns": cfg["allow_patterns"],
    }
    if cfg["revision"]:
        kwargs["revision"] = cfg["revision"]
    snapshot = snapshot_download(cfg["model_id"], **kwargs)
    model = load_model(Path(snapshot))
    if engine == "csm" and not os.environ.get("HF_TOKEN"):
        # Avoid fetching gated sesame/csm-1b reference prompts when unauthenticated.
        model._use_default_voice_prompt = False
    return model


class SpeechHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self):
        super().setup()
        self.connection.settimeout(10)

    def log_request(self, code="-", size="-"):
        # Keep routine health polling out of the service logs.
        if str(code) != "200":
            super().log_request(code, size)

    def respond(self, status, content_type, body):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass  # The app may have cancelled synthesis.

    def respond_json(self, status, body):
        self.respond(status, "application/json", json.dumps(body).encode())

    def do_GET(self):
        if self.path != "/health":
            self.respond_json(404, {"error": "Unknown route"})
            return
        self.respond_json(200, {
            "ok": True,
            "engine": self.server.engine_cfg["label"],
            "engines": sorted(ENGINES.keys()),
            "model": self.server.engine_cfg["model_id"],
            "voices": self.server.voices,
        })

    def do_POST(self):
        if self.path not in ("/synthesize", "/synthesize/stream"):
            self.respond_json(404, {"error": "Unknown route"})
            return
        if self.headers.get_content_type() != "application/json":
            self.respond_json(415, {"error": "Expected application/json"})
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= MAX_BODY_BYTES:
                raise ValueError
            payload = json.loads(self.rfile.read(length))
            text = payload.get("text")
            engine = payload.get("engine") or self.server.engine
            accent = payload.get("accent", "en-us")
            voice = payload.get("voice", DEFAULT_VOICE)
            style = payload.get("style", "conversational")
            speed = payload.get("speed", 1.0)
            if not isinstance(text, str) or not text.strip():
                raise ValueError
            if not isinstance(engine, str) or engine not in ENGINES:
                raise ValueError
            if engine == "qwen3":
                if accent not in ACCENTS or style not in STYLES:
                    raise ValueError
                if self.server.engine == "qwen3" and voice not in self.server.voices:
                    raise ValueError
            if type(speed) not in (int, float) or not math.isfinite(speed):
                raise ValueError
        except (AttributeError, ValueError, TypeError, OverflowError):
            self.respond_json(400, {"error": "Invalid synthesis request"})
            return

        speed = min(1.4, max(0.8, speed))
        if self.path == "/synthesize/stream":
            self._handle_stream(engine, text.strip(), voice, accent, style)
            return

        try:
            with self.server.inference_lock:
                self.server.ensure_engine(engine)
                if engine == "qwen3" and voice not in self.server.voices:
                    self.respond_json(400, {"error": "Invalid synthesis request"})
                    return
                audio = self.server.worker.submit(
                    synthesize, self.server.engine, self.server.model, text.strip(), voice, accent, style, speed,
                ).result()
        except Exception:
            logging.exception("%s synthesis failed", self.server.engine_cfg["label"])
            self.respond_json(500, {"error": f"{self.server.engine_cfg['label']} synthesis failed"})
            return
        self.respond(200, "audio/wav", audio)

    def _handle_stream(self, engine, text, voice, accent, style):
        out_queue = queue.Queue()
        cancel_event = threading.Event()
        headers_sent = False
        try:
            with self.server.inference_lock:
                self.server.ensure_engine(engine)
                if engine == "qwen3" and voice not in self.server.voices:
                    self.respond_json(400, {"error": "Invalid synthesis request"})
                    return
                future = self.server.worker.submit(
                    stream_pcm, self.server.engine, self.server.model, text, voice, accent, style, out_queue, cancel_event,
                )
                while True:
                    item = out_queue.get()
                    if item is None:
                        break
                    if isinstance(item, Exception):
                        raise item
                    if not headers_sent:
                        self.send_response(200)
                        self.send_header("Content-Type", "audio/pcm")
                        self.send_header("X-Sample-Rate", str(self.server.sample_rate))
                        self.send_header("X-Channels", "1")
                        self.send_header("Transfer-Encoding", "chunked")
                        self.end_headers()
                        headers_sent = True
                    self.wfile.write(f"{len(item):x}\r\n".encode("ascii") + item + b"\r\n")
                    self.wfile.flush()
                future.result()
                if headers_sent:
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                else:
                    self.respond_json(500, {"error": "Synthesis returned no samples"})
        except (BrokenPipeError, ConnectionResetError):
            cancel_event.set()
        except Exception:
            cancel_event.set()
            logging.exception("%s streaming synthesis failed", self.server.engine_cfg["label"])
            if not headers_sent:
                self.respond_json(500, {"error": f"{self.server.engine_cfg['label']} synthesis failed"})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8181)
    parser.add_argument(
        "--engine",
        choices=sorted(ENGINES.keys()),
        default=DEFAULT_ENGINE if DEFAULT_ENGINE in ENGINES else "qwen3",
        help="TTS engine backend (default: T3_TTS_ENGINE or qwen3)",
    )
    parser.add_argument("--check", action="store_true", help="synthesize a test sentence and exit")
    options = parser.parse_args()
    cfg = ENGINES[options.engine]
    if options.check:
        model = load_engine_model(options.engine, download=True)
        default_voice = DEFAULT_VOICE if options.engine == "qwen3" else "0"
        audio = synthesize(options.engine, model, "Everything is ready.", default_voice, "en-us", "conversational", 1.05)
        print(f"{cfg['model_id']} synthesis passed ({len(audio):,} WAV bytes).")
        return
    # Keep model loading and inference on the same thread for MLX's Metal streams.
    with ThreadPoolExecutor(max_workers=1) as worker:
        model = worker.submit(load_engine_model, options.engine, download=False).result()
        with SpeechServer(options.port, options.engine, model, worker) as server:
            print(f"{cfg['label']} listening on 127.0.0.1:{server.server_port}", flush=True)
            try:
                server.serve_forever()
            except KeyboardInterrupt:
                pass


if __name__ == "__main__":
    main()
