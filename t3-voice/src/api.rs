//! Lightweight local HTTP/JSON control API (127.0.0.1:8179) for the native SwiftUI MenuBarExtra app.

use crate::config::{AppConfig, ConfigPatch};
use crate::orchestrator::{self, OrchestratorState, SharedOrchestrator};
use crate::stt;
use crate::t3::SendMode;
use anyhow::Context;
use serde_json::json;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::time::Duration;
use voice_core::commands::{TriggerCommand, clean_learned_phrase};

const API_ADDR: &str = "127.0.0.1:8179";

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct ActiveWindow {
    project: String,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct LearnTriggerRequest {
    command: TriggerCommand,
    #[serde(default = "default_learning_duration_ms")]
    duration_ms: u64,
    #[serde(default = "default_save")]
    save: bool,
}

fn default_learning_duration_ms() -> u64 {
    2500
}

fn default_save() -> bool {
    true
}

#[derive(serde::Deserialize)]
struct ClearAliasesRequest {
    command: TriggerCommand,
}

pub fn start_api_server(orch: SharedOrchestrator) -> anyhow::Result<()> {
    let listener = TcpListener::bind(API_ADDR)
        .with_context(|| format!("Failed to bind voice API at {API_ADDR}"))?;
    eprintln!("[API] Listening on http://{API_ADDR}");
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let orch = Arc::clone(&orch);
            std::thread::spawn(move || {
                let _ = handle_connection(stream, &orch);
            });
        }
    });
    Ok(())
}

fn handle_connection(mut stream: TcpStream, orch: &SharedOrchestrator) -> std::io::Result<()> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut request_line = String::new();
    if reader.read_line(&mut request_line)? == 0 {
        return Ok(());
    }

    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("GET");
    let path = parts.next().unwrap_or("/");

    let mut content_length: usize = 0;
    loop {
        let mut header = String::new();
        reader.read_line(&mut header)?;
        let trimmed = header.trim();
        if trimmed.is_empty() {
            break;
        }
        if let Some((k, v)) = trimmed.split_once(':')
            && k.eq_ignore_ascii_case("content-length")
        {
            content_length = v.trim().parse().unwrap_or(0);
        }
    }

    let mut body = vec![0_u8; content_length.min(65_536)];
    if content_length > 0 {
        reader.read_exact(&mut body)?;
    }
    let body_str = String::from_utf8_lossy(&body).trim().to_string();

    match (method, path) {
        ("GET", "/state") => {}
        ("POST", "/toggle-listen") => {
            orchestrator::toggle_listening(orch);
        }
        ("POST", "/toggle-mute") => {
            orchestrator::toggle_mute(orch);
        }
        ("POST", "/config") => {
            let patch = match serde_json::from_slice(&body) {
                Ok(patch) => patch,
                Err(err) => {
                    return write_json(
                        &mut stream,
                        "400 Bad Request",
                        &json!({ "error": format!("Invalid config patch: {err}") }),
                    );
                }
            };
            return update_config(&mut stream, orch, patch);
        }
        ("POST", "/learn-trigger") => {
            return learn_trigger(&mut stream, orch, &body);
        }
        ("POST", "/clear-aliases") => {
            return clear_aliases(&mut stream, orch, &body);
        }
        ("POST", "/auto-mute") => {
            let mut g = orch.lock().unwrap();
            let enabled = match body_str.as_str() {
                "true" => true,
                "false" => false,
                "" => !g.config.auto_mute_after_send,
                _ => {
                    drop(g);
                    return write_json(
                        &mut stream,
                        "400 Bad Request",
                        &json!({ "error": "Expected true, false, or an empty body" }),
                    );
                }
            };
            let mut config = g.config.clone();
            config.auto_mute_after_send = enabled;
            if let Err(err) = config.save() {
                drop(g);
                eprintln!("[API] Failed to save auto-mute setting: {err:#}");
                return write_json(
                    &mut stream,
                    "500 Internal Server Error",
                    &json!({ "error": "Could not save auto-mute setting" }),
                );
            }
            g.config = config;
            let snapshot = state_snapshot(&g);
            drop(g);
            return write_json(&mut stream, "200 OK", &snapshot);
        }
        ("POST", "/speaking") => {
            let speaking = match body_str.as_str() {
                "true" => true,
                "false" => false,
                _ => {
                    return write_json(
                        &mut stream,
                        "400 Bad Request",
                        &json!({ "error": "Expected true or false" }),
                    );
                }
            };
            orch.lock().unwrap().set_speaking(speaking);
        }
        ("POST", "/clear") => {
            orchestrator::clear_buffer(orch);
        }
        ("POST", "/send") => {
            let buf = orch.lock().unwrap().transcript_buffer.clone();
            if !buf.trim().is_empty() {
                orchestrator::dispatch_prompt(orch, buf, SendMode::Auto);
            }
        }
        ("POST", "/steer") => {
            let buf = orch.lock().unwrap().transcript_buffer.clone();
            if !buf.trim().is_empty() {
                orchestrator::dispatch_prompt(orch, buf, SendMode::Steer);
            }
        }
        ("POST", "/refresh") => {
            orchestrator::refresh_threads_and_devices(orch);
        }
        ("POST", "/active-window") => {
            let window: ActiveWindow = match serde_json::from_slice(&body) {
                Ok(window) => window,
                Err(err) => {
                    return write_json(
                        &mut stream,
                        "400 Bad Request",
                        &json!({ "error": format!("Invalid active window: {err}") }),
                    );
                }
            };
            if let Err(err) = orchestrator::refresh_project_threads(orch, &window.project) {
                eprintln!("[API] Failed to refresh T3 project: {err:#}");
                return write_json(
                    &mut stream,
                    "502 Bad Gateway",
                    &json!({ "error": "Could not refresh T3 project threads" }),
                );
            }
        }
        ("POST", "/focused-thread") => {
            orch.lock()
                .unwrap()
                .set_focused_thread((!body_str.is_empty()).then_some(body_str));
        }
        ("POST", "/thread" | "/lock-thread") => {
            if !body_str.is_empty() {
                let mut g = orch.lock().unwrap();
                if let Err(err) = g.lock_thread_manually(&body_str, &AppConfig::config_path()) {
                    eprintln!("[API] Failed to save manual thread lock: {err:#}");
                }
            }
        }
        ("POST", "/device") => {
            return update_config(
                &mut stream,
                orch,
                ConfigPatch {
                    input_device: Some((!body_str.is_empty()).then_some(body_str)),
                    ..ConfigPatch::default()
                },
            );
        }
        ("POST", "/quit") => {
            orchestrator::stop_listening(orch);
            write_json(&mut stream, "200 OK", &json!({ "ok": true }))?;
            std::process::exit(0);
        }
        _ => {
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            stream.write_all(resp.as_bytes())?;
            return Ok(());
        }
    }

    let snapshot = state_snapshot(&orch.lock().unwrap());
    write_json(&mut stream, "200 OK", &snapshot)
}

fn learn_trigger(
    stream: &mut TcpStream,
    orch: &SharedOrchestrator,
    body: &[u8],
) -> std::io::Result<()> {
    let LearnTriggerRequest {
        command,
        duration_ms,
        save,
    } = match serde_json::from_slice(body) {
        Ok(request) => request,
        Err(err) => {
            return write_json(
                stream,
                "400 Bad Request",
                &json!({ "error": err.to_string() }),
            );
        }
    };
    if !(1..=10_000).contains(&duration_ms) {
        return write_json(
            stream,
            "400 Bad Request",
            &json!({ "error": "durationMs must be between 1 and 10000" }),
        );
    }
    let Some(clip) = orchestrator::record_learning_clip(orch, Duration::from_millis(duration_ms))
    else {
        return write_json(
            stream,
            "409 Conflict",
            &json!({ "error": "Already recording a trigger phrase" }),
        );
    };
    let heard = match clip {
        Ok((_, samples)) if samples.is_empty() => String::new(),
        Ok((config, samples)) => match stt::transcribe(&samples, &config, false) {
            Ok(raw) => clean_learned_phrase(&raw),
            Err(err) => {
                eprintln!("[API] Failed to transcribe trigger: {err:#}");
                return write_json(
                    stream,
                    "502 Bad Gateway",
                    &json!({ "error": "Could not transcribe trigger phrase" }),
                );
            }
        },
        Err(err) => {
            eprintln!("[API] Failed to record trigger: {err:#}");
            return write_json(
                stream,
                "500 Internal Server Error",
                &json!({ "error": "Could not record from microphone" }),
            );
        }
    };

    let response = {
        let mut state = orch.lock().unwrap();
        state.learn_alias(command, &heard, save, &AppConfig::config_path())
            .map(|added| json!({ "heard": heard, "added": added, "aliases": state.config.aliases(command) }))
    };
    alias_response(stream, response)
}

fn clear_aliases(
    stream: &mut TcpStream,
    orch: &SharedOrchestrator,
    body: &[u8],
) -> std::io::Result<()> {
    let ClearAliasesRequest { command } = match serde_json::from_slice(body) {
        Ok(request) => request,
        Err(err) => {
            return write_json(
                stream,
                "400 Bad Request",
                &json!({ "error": err.to_string() }),
            );
        }
    };
    let response = {
        let mut state = orch.lock().unwrap();
        state
            .clear_aliases(command, &AppConfig::config_path())
            .map(|()| json!({ "aliases": state.config.aliases(command) }))
    };
    alias_response(stream, response)
}

fn alias_response(
    stream: &mut TcpStream,
    response: anyhow::Result<serde_json::Value>,
) -> std::io::Result<()> {
    match response {
        Ok(response) => write_json(stream, "200 OK", &response),
        Err(err) => {
            eprintln!("[API] Failed to save aliases: {err:#}");
            write_json(
                stream,
                "500 Internal Server Error",
                &json!({ "error": "Could not save learned aliases" }),
            )
        }
    }
}

fn update_config(
    stream: &mut TcpStream,
    orch: &SharedOrchestrator,
    patch: ConfigPatch,
) -> std::io::Result<()> {
    let mut g = orch.lock().unwrap();
    if let Err(err) = g.update_config(orch, patch, &AppConfig::config_path()) {
        eprintln!("[API] Failed to save config: {err:#}");
        return write_json(
            stream,
            "500 Internal Server Error",
            &json!({ "error": "Could not save settings" }),
        );
    }
    let snapshot = state_snapshot(&g);
    drop(g);
    write_json(stream, "200 OK", &snapshot)
}

fn state_snapshot(g: &OrchestratorState) -> serde_json::Value {
    json!({
        "appVersion": crate::APP_VERSION,
        "state": g.state,
        "statusMessage": g.status_message,
        "inputLevel": g.input_level(),
        "transcriptBuffer": g.transcript_buffer,
        "eventLog": g.event_log,
        "lastNotification": g.last_notification,
        "threads": g.threads,
        "inputDevices": g.input_devices,
        "lockedThreadId": g.config.locked_thread_id,
        "focusedThreadId": g.focused_thread_id,
        "autoFollowActiveThread": g.config.auto_follow_active_thread,
        "activeProject": g.active_project,
        "inputDevice": g.config.input_device,
        "triggerSend": g.config.trigger_send,
        "triggerSteer": g.config.trigger_steer,
        "triggerClear": g.config.trigger_clear,
        "triggerMute": g.config.trigger_mute,
        "triggerUnmute": g.config.trigger_unmute,
        "triggerStop": g.config.trigger_stop,
        "triggerReadAloud": g.config.trigger_read_aloud,
        "aliasesSend": g.config.aliases_send,
        "aliasesSteer": g.config.aliases_steer,
        "aliasesClear": g.config.aliases_clear,
        "aliasesMute": g.config.aliases_mute,
        "aliasesUnmute": g.config.aliases_unmute,
        "aliasesStop": g.config.aliases_stop,
        "aliasesReadAloud": g.config.aliases_read_aloud,
        "silenceMs": g.config.silence_ms,
        "autoMuteAfterSend": g.config.auto_mute_after_send,
        "readAloudOnComplete": g.config.read_aloud_on_complete,
        "lastSpokenSummary": g.latest_speech(),
        "lastSoundCue": g.last_sound_cue,
        "speaking": g.speech_suppressed,
        "stopSpeakingSeq": g.stop_speaking_seq,
    })
}

fn write_json(
    stream: &mut TcpStream,
    status: &str,
    val: &serde_json::Value,
) -> std::io::Result<()> {
    let body = serde_json::to_string(val).unwrap_or_else(|_| "{}".to_string());
    let header = format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(body.as_bytes())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use voice_core::protocol::ListeningState;

    #[test]
    fn learning_request_defaults_and_snapshot_fields_match_the_api_contract() {
        let request: LearnTriggerRequest = serde_json::from_str(r#"{"command":"send"}"#).unwrap();
        assert_eq!(request.command, TriggerCommand::Send);
        assert_eq!(request.duration_ms, 2500);
        assert!(request.save);
        let request: LearnTriggerRequest =
            serde_json::from_str(r#"{"command":"read_aloud"}"#).unwrap();
        assert_eq!(request.command, TriggerCommand::ReadAloud);
        let request: ClearAliasesRequest =
            serde_json::from_str(r#"{"command":"read_aloud"}"#).unwrap();
        assert_eq!(request.command, TriggerCommand::ReadAloud);
        assert!(serde_json::from_str::<LearnTriggerRequest>(r#"{"command":"elaborate"}"#).is_err());
        assert!(serde_json::from_str::<ClearAliasesRequest>(r#"{"command":"elaborate"}"#).is_err());

        let mut state = orchestrator::test_state(ListeningState::Stopped, AppConfig::default());
        let patch: ConfigPatch =
            serde_json::from_str(r#"{"aliasesSend":["grow old, mate"],"triggerReadAloud":"say it","aliasesReadAloud":["repeat it"]}"#).unwrap();
        state.config.apply_patch(patch);
        let snapshot = state_snapshot(&state);
        assert_eq!(snapshot["aliasesSend"], json!(["grow old, mate"]));
        assert_eq!(snapshot["triggerReadAloud"], "say it");
        assert_eq!(snapshot["aliasesReadAloud"], json!(["repeat it"]));
        for field in [
            "aliasesSteer",
            "aliasesClear",
            "aliasesMute",
            "aliasesUnmute",
            "aliasesStop",
        ] {
            assert_eq!(snapshot[field], json!([]));
        }
        assert_eq!(snapshot["appVersion"], include_str!("../VERSION").trim());
    }
}
