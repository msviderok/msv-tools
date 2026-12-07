#!/usr/bin/env python3
"""Serve local speech-to-text (MLX Parakeet/Whisper or Cohere Transcribe 2) over loopback."""

import argparse
import json
import logging
import tempfile
import threading
from concurrent.futures import ThreadPoolExecutor
from email.parser import BytesParser
from email.policy import default as email_default_policy
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from huggingface_hub import snapshot_download

MODELS = {
    "parakeet": "mlx-community/parakeet-tdt-0.6b-v2",
    "whisper_turbo": "mlx-community/whisper-large-v3-turbo",
    "cohere_transcribe_2_nano": "CohereLabs/cohere-transcribe-2.0-nano",
    "cohere_transcribe_2": "CohereLabs/cohere-transcribe-2.0",
}
COHERE_MODELS = {"cohere_transcribe_2_nano", "cohere_transcribe_2"}
DEFAULT_MODEL = "parakeet"
CACHE_ROOT = Path.home() / ".local/share/t3-voice/stt-cache"
MAX_BODY_BYTES = 25 * 1024 * 1024


class SttServer(ThreadingHTTPServer):
    def __init__(self, port, model, model_key, model_id, worker):
        self.model = model
        self.model_key = model_key
        self.model_id = model_id
        self.worker = worker
        # Serialize inference while keeping /health responsive during transcription.
        self.inference_lock = threading.Lock()
        super().__init__(("127.0.0.1", port), SttHandler)


def load_asr(model_key, *, download):
    model_id = MODELS[model_key]
    cache_dir = CACHE_ROOT / model_key
    local_dir = CACHE_ROOT / f"{model_key}-model"
    if model_key in COHERE_MODELS:
        import torch
        from transformers import AutoModelForSpeechSeq2Seq, AutoProcessor

        snapshot_download(
            model_id,
            cache_dir=cache_dir,
            local_dir=local_dir,
            local_files_only=not download,
        )
        device = "mps" if torch.backends.mps.is_available() else "cpu"
        dtype = torch.bfloat16 if device == "mps" else torch.float32
        processor = AutoProcessor.from_pretrained(local_dir)
        model = AutoModelForSpeechSeq2Seq.from_pretrained(local_dir, dtype=dtype).to(device).eval()
        return (model, processor), model_id

    from mlx_audio.stt.utils import load_model

    snapshot_download(
        model_id,
        cache_dir=cache_dir,
        local_dir=local_dir,
        local_files_only=not download,
        allow_patterns=["*.json", "*.safetensors", "*.txt", "*.model", "*.tiktoken", "*.vocab"],
    )
    return load_model(local_dir), model_id


def transcribe_wav(model, model_key, wav_bytes):
    with tempfile.NamedTemporaryFile(suffix=".wav", delete=True) as tmp:
        tmp.write(wav_bytes)
        tmp.flush()
        if model_key in COHERE_MODELS:
            import torch

            cohere_model, processor = model
            inputs = processor.apply_transcription_request(tmp.name, language="en").to(
                cohere_model.device, dtype=cohere_model.dtype
            )
            with torch.inference_mode():
                outputs = cohere_model.generate(**inputs)
            decoded = processor.decode(
                outputs,
                skip_special_tokens=True,
                audio_chunk_index=inputs["audio_chunk_index"],
            )
            text = decoded[0] if isinstance(decoded, list) and decoded else decoded
            return str(text).strip() if text is not None else ""
        if model_key == "whisper_turbo":
            result = model.generate(tmp.name, language="en")
        else:
            result = model.generate(tmp.name)
    text = getattr(result, "text", result)
    return str(text).strip() if text is not None else ""


def extract_multipart_file(content_type, body):
    header = f"Content-Type: {content_type}\r\nMIME-Version: 1.0\r\n\r\n".encode("latin-1")
    message = BytesParser(policy=email_default_policy).parsebytes(header + body)
    if not message.is_multipart():
        return None
    for part in message.iter_parts():
        if part.get_param("name", header="content-disposition") == "file":
            return part.get_payload(decode=True)
    return None


class SttHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self):
        super().setup()
        self.connection.settimeout(30)

    def log_request(self, code="-", size="-"):
        if str(code) != "200":
            super().log_request(code, size)

    def respond_json(self, status, body):
        encoded = json.dumps(body).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        try:
            self.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        if self.path != "/health":
            self.respond_json(404, {"error": "Unknown route"})
            return
        self.respond_json(
            200,
            {"ok": True, "engine": self.server.model_key, "model": self.server.model_id},
        )

    def do_POST(self):
        if self.path != "/inference":
            self.respond_json(404, {"error": "Unknown route"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= MAX_BODY_BYTES:
                raise ValueError("Invalid body length")
            body = self.rfile.read(length)
            content_type = self.headers.get("Content-Type", "")
            if content_type.startswith("multipart/form-data"):
                wav_bytes = extract_multipart_file(content_type, body)
            else:
                wav_bytes = body
            if not wav_bytes:
                raise ValueError("Missing audio file")
        except (ValueError, TypeError):
            self.respond_json(400, {"error": "Invalid transcription request"})
            return

        try:
            with self.server.inference_lock:
                text = self.server.worker.submit(
                    transcribe_wav, self.server.model, self.server.model_key, wav_bytes
                ).result()
        except Exception:
            logging.exception("STT transcription failed (%s)", self.server.model_key)
            self.respond_json(500, {"error": "STT transcription failed"})
            return
        self.respond_json(200, {"text": text})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8178)
    parser.add_argument("--model", choices=sorted(MODELS), default=DEFAULT_MODEL)
    parser.add_argument("--download", action="store_true")
    parser.add_argument("--offline", action="store_true")
    options = parser.parse_args()

    model, model_id = load_asr(options.model, download=not options.offline)
    if options.download:
        print(f"Downloaded {model_id}")
        return

    with ThreadPoolExecutor(max_workers=1) as worker:
        with SttServer(options.port, model, options.model, model_id, worker) as server:
            print(
                f"STT ({options.model}: {model_id}) listening on 127.0.0.1:{server.server_port}",
                flush=True,
            )
            try:
                server.serve_forever()
            except KeyboardInterrupt:
                pass


if __name__ == "__main__":
    main()
