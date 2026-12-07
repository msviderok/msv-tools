use crate::config::AppConfig;
use anyhow::{Context, Result};
use reqwest::blocking::multipart;
use serde::Deserialize;
use std::io::Write;
use std::process::Command;
use std::time::Duration;
use voice_core::wav::encode_wav_16k;

#[derive(Debug, Deserialize)]
struct WhisperServerResponse {
    text: String,
}

/// Transcribe a 16kHz mono PCM segment using local `whisper-server` (preferred, keeps Metal model warm)
/// with automatic fallback to `whisper-cli`.
pub fn transcribe(samples: &[f32], cfg: &AppConfig, barge_in: bool) -> Result<String> {
    transcribe_wav(&encode_wav_16k(samples)?, cfg, barge_in, None)
}

pub fn transcribe_wav(
    wav_bytes: &[u8],
    cfg: &AppConfig,
    barge_in: bool,
    prompt: Option<&str>,
) -> Result<String> {
    let prompt_hint = cfg.voice_settings().prompt_hint();

    let hint = prompt.unwrap_or(if barge_in {
        "stop. okay okay. kk."
    } else {
        &prompt_hint
    });

    // 1. Try local whisper-server HTTP endpoint first
    match transcribe_via_server(wav_bytes, &cfg.whisper_server_url, hint) {
        Ok(text) => Ok(text),
        // 2. Fallback to `whisper-cli` (from `brew install whisper-cpp`)
        Err(error) => transcribe_via_cli(wav_bytes, &cfg.whisper_model_path, hint)
            .with_context(|| format!("whisper-server failed: {error:#}")),
    }
}

fn transcribe_via_server(wav_bytes: &[u8], url: &str, prompt_hint: &str) -> Result<String> {
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(10))
        .build()?;

    let part = multipart::Part::bytes(wav_bytes.to_vec())
        .file_name("chunk.wav")
        .mime_str("audio/wav")?;
    let form = multipart::Form::new()
        .part("file", part)
        .text("response_format", "json")
        .text("temperature", "0.0")
        .text("prompt", prompt_hint.to_string());

    let resp = client.post(url).multipart(form).send()?;
    if !resp.status().is_success() {
        anyhow::bail!("whisper-server returned {}", resp.status());
    }
    let parsed: WhisperServerResponse = resp.json()?;
    Ok(parsed.text)
}

fn transcribe_via_cli(wav_bytes: &[u8], model_path: &str, prompt_hint: &str) -> Result<String> {
    let mut wav_file = tempfile::Builder::new()
        .prefix("voice-control-")
        .suffix(".wav")
        .tempfile()?;
    wav_file.write_all(wav_bytes)?;

    let mut command = Command::new("whisper-cli");
    command.args(["-m", model_path, "-f"]);
    command
        .arg(wav_file.path())
        .args(["--no-timestamps", "-nt"]);
    if !prompt_hint.is_empty() {
        command.args(["--prompt", prompt_hint]);
    }
    let output = command
        .output()
        .context("whisper-cli not found — run `brew install whisper-cpp`")?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        anyhow::bail!("whisper-cli failed: {stderr}");
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}
