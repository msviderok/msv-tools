//! Authenticated, loopback-only HTTP API for a Tailscale Serve HTTPS frontend.

use crate::config::{AppConfig, ConfigPatch};
use crate::orchestrator::{self, SharedOrchestrator};
use crate::{stt, t3};
use anyhow::{Context, Result, ensure};
use axum::body::{Body, Bytes};
use axum::extract::{DefaultBodyLimit, Query, Request, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::fs::{self, OpenOptions, Permissions};
use std::io::{ErrorKind, Read, Write};
use std::net::{SocketAddr, TcpListener};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Duration;
use subtle::ConstantTimeEq;
use voice_core::new_thread::{NewThread, NewThreadIntent};
use voice_core::protocol::{
    HealthResponse, MobileThreadDetail, SendRequest, SttQuery, SttResponse, T3Thread, ThreadQuery,
    TtsRequest, VoiceSettings, VoiceSettingsPatch,
};
use voice_core::summary::format_spoken_summary;

const DEFAULT_ADDR: &str = "127.0.0.1:8180";
const TTS_ORIGIN: &str = "http://127.0.0.1:8181";
const MAX_JSON: usize = 64 * 1024;
const MAX_WAV: usize = 2 * 1024 * 1024;
const MAX_TOKEN: usize = 4096;
static LOCAL_WORK: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(8);

#[derive(Clone)]
struct Gateway {
    orch: SharedOrchestrator,
    config_path: PathBuf,
    tts_origin: String,
    client: reqwest::Client,
}

pub fn start_gateway(orch: SharedOrchestrator) -> Result<()> {
    let configured_addr =
        std::env::var("T3_VOICE_GATEWAY_ADDR").unwrap_or_else(|_| DEFAULT_ADDR.into());
    let addr = loopback_addr(&configured_addr)?;
    let listener = TcpListener::bind(addr).with_context(|| format!("Could not bind {addr}"))?;
    listener.set_nonblocking(true)?;
    let token = match std::env::var("T3_VOICE_GATEWAY_TOKEN") {
        Ok(token) => token_digest(&token)?,
        Err(std::env::VarError::NotPresent) => {
            let home = dirs::home_dir().context("Could not locate the home directory")?;
            load_or_create_token(&home.join(".config/t3-voice/gateway-token"))?
        }
        Err(err) => return Err(err.into()),
    };
    let gateway = Gateway {
        orch,
        config_path: AppConfig::config_path(),
        tts_origin: TTS_ORIGIN.into(),
        client: reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(60))
            .build()?,
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    let addr = listener.local_addr()?;
    std::thread::Builder::new()
        .name("mobile-gateway".into())
        .spawn(move || {
            let result = runtime.block_on(async {
                let listener = tokio::net::TcpListener::from_std(listener)?;
                axum::serve(listener, router(gateway, token)).await
            });
            if let Err(err) = result {
                eprintln!("[Gateway] Listener stopped: {err}");
            }
        })?;
    eprintln!("[Gateway] Listening on http://{addr}");
    Ok(())
}

fn loopback_addr(value: &str) -> Result<SocketAddr> {
    let addr: SocketAddr = value.parse().context("Invalid T3_VOICE_GATEWAY_ADDR")?;
    ensure!(
        addr.ip().is_loopback(),
        "T3_VOICE_GATEWAY_ADDR must be loopback"
    );
    Ok(addr)
}

fn token_digest(token: &str) -> Result<[u8; 32]> {
    ensure!(
        !token.is_empty()
            && token.len() <= MAX_TOKEN
            && token.bytes().all(|b| b.is_ascii_graphic()),
        "Invalid mobile gateway token"
    );
    Ok(Sha256::digest(token.as_bytes()).into())
}

fn load_or_create_token(path: &Path) -> Result<[u8; 32]> {
    match read_token(path) {
        Ok(digest) => return Ok(digest),
        Err(err)
            if err
                .downcast_ref::<std::io::Error>()
                .is_some_and(|e| e.kind() == ErrorKind::NotFound) => {}
        Err(err) => return Err(err),
    }

    let parent = path.parent().context("Missing token directory")?;
    fs::create_dir_all(parent)?;
    let mut bytes = [0_u8; 32];
    getrandom::fill(&mut bytes).map_err(|err| anyhow::anyhow!("Token generation failed: {err}"))?;
    let token: String = bytes.iter().map(|byte| format!("{byte:02x}")).collect();
    let mut file = tempfile::NamedTempFile::new_in(parent)?;
    file.as_file()
        .set_permissions(Permissions::from_mode(0o600))?;
    file.write_all(token.as_bytes())?;
    file.write_all(b"\n")?;
    file.as_file().sync_all()?;
    match file.persist_noclobber(path) {
        Ok(_) => token_digest(&token),
        Err(err) if err.error.kind() == ErrorKind::AlreadyExists => read_token(path),
        Err(err) => Err(err.into()),
    }
}

fn read_token(path: &Path) -> Result<[u8; 32]> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let metadata = file.metadata()?;
    ensure!(
        metadata.is_file() && metadata.mode() & 0o777 == 0o600,
        "Mobile gateway token must be a regular file with 0600 permissions"
    );
    let mut token = String::new();
    file.take((MAX_TOKEN + 3) as u64)
        .read_to_string(&mut token)?;
    ensure!(
        token.len() <= MAX_TOKEN + 2,
        "Mobile gateway token file is too large"
    );
    token_digest(
        token
            .strip_suffix("\r\n")
            .or_else(|| token.strip_suffix('\n'))
            .unwrap_or(&token),
    )
}

fn router(gateway: Gateway, token: [u8; 32]) -> Router {
    let mobile = Router::new()
        .route("/health", get(health))
        .route(
            "/stt",
            post(transcribe).layer(DefaultBodyLimit::max(MAX_WAV)),
        )
        .route("/tts", post(synthesize))
        .route("/tts/stream", post(synthesize_stream))
        .route("/t3/threads", get(list_threads))
        .route("/t3/send", post(send))
        .route("/t3/thread", get(thread_detail))
        .route("/config", get(read_config).post(patch_config))
        .fallback(|| async { StatusCode::NOT_FOUND })
        .layer(DefaultBodyLimit::max(MAX_JSON))
        .layer(middleware::from_fn_with_state(token, authorize))
        .with_state(gateway);
    Router::new().nest("/mobile", mobile)
}

async fn authorize(State(expected): State<[u8; 32]>, request: Request, next: Next) -> Response {
    let mut headers = request.headers().get_all(header::AUTHORIZATION).iter();
    let digest = headers
        .next()
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.split_once(' '))
        .filter(|(scheme, _)| scheme.eq_ignore_ascii_case("bearer"))
        .and_then(|(_, token)| token_digest(token).ok());
    if headers.next().is_none() && digest.is_some_and(|digest| bool::from(digest.ct_eq(&expected)))
    {
        return next.run(request).await;
    }
    (
        StatusCode::UNAUTHORIZED,
        [(header::WWW_AUTHENTICATE, "Bearer")],
        Json(json!({"error": "Bearer token required"})),
    )
        .into_response()
}

struct GatewayError(StatusCode, &'static str);

impl IntoResponse for GatewayError {
    fn into_response(self) -> Response {
        (self.0, Json(json!({ "error": self.1 }))).into_response()
    }
}

fn upstream_error(message: &'static str) -> GatewayError {
    GatewayError(StatusCode::BAD_GATEWAY, message)
}

async fn run_local<T: Send + 'static>(
    message: &'static str,
    operation: impl FnOnce() -> Result<T> + Send + 'static,
) -> Result<T, GatewayError> {
    let permit = LOCAL_WORK
        .try_acquire()
        .map_err(|_| GatewayError(StatusCode::SERVICE_UNAVAILABLE, "Gateway is busy"))?;
    tokio::task::spawn_blocking(move || {
        let _permit = permit;
        operation()
    })
    .await
    .map_err(|_| upstream_error(message))?
    .map_err(|_| upstream_error(message))
}

async fn health(State(gateway): State<Gateway>) -> Json<HealthResponse> {
    let whisper_url = gateway
        .orch
        .lock()
        .unwrap()
        .config
        .whisper_server_url
        .clone();
    let whisper = async {
        let Ok(mut url) = reqwest::Url::parse(&whisper_url) else {
            return false;
        };
        let parent = url.path().rsplit_once('/').map_or("", |(parent, _)| parent);
        url.set_path(&format!("{parent}/health"));
        url.set_query(None);
        reachable(gateway.client.get(url)).await
    };
    let (whisper_reachable, neural_tts_reachable, t3) = tokio::join!(
        whisper,
        reachable(gateway.client.get(format!("{}/health", gateway.tts_origin))),
        tokio::time::timeout(
            Duration::from_secs(2),
            run_local("T3 unavailable", t3::list_threads)
        ),
    );
    Json(HealthResponse {
        app_version: crate::APP_VERSION.into(),
        ok: true,
        whisper_reachable,
        neural_tts_reachable,
        t3_available: matches!(t3, Ok(Ok(_))),
    })
}

async fn reachable(request: reqwest::RequestBuilder) -> bool {
    request
        .timeout(Duration::from_secs(2))
        .send()
        .await
        .is_ok_and(|r| r.status().is_success())
}

async fn transcribe(
    State(gateway): State<Gateway>,
    Query(query): Query<SttQuery>,
    headers: HeaderMap,
    wav: Bytes,
) -> Result<Json<SttResponse>, GatewayError> {
    let content_type = headers
        .get(header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok());
    if !content_type.is_some_and(|value| {
        value
            .split(';')
            .next()
            .is_some_and(|mime| mime.trim().eq_ignore_ascii_case("audio/wav"))
    }) {
        return Err(GatewayError(
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            "Expected audio/wav",
        ));
    }
    if wav.get(..4) != Some(b"RIFF") || wav.get(8..12) != Some(b"WAVE") {
        return Err(GatewayError(
            StatusCode::BAD_REQUEST,
            "Expected a RIFF/WAVE body",
        ));
    }
    let config = gateway.orch.lock().unwrap().config.clone();
    let text = run_local("Speech transcription failed", move || {
        stt::transcribe_wav(&wav, &config, query.barge_in, query.prompt.as_deref())
    })
    .await?;
    Ok(Json(SttResponse { text }))
}

async fn synthesize(
    State(gateway): State<Gateway>,
    Json(request): Json<TtsRequest>,
) -> Result<Response, GatewayError> {
    let response = gateway
        .client
        .post(format!("{}/synthesize", gateway.tts_origin))
        .json(&request)
        .send()
        .await
        .map_err(|_| upstream_error("Neural TTS unavailable"))?;
    if response.status() == StatusCode::BAD_REQUEST {
        return Err(GatewayError(
            StatusCode::BAD_REQUEST,
            "Invalid synthesis request",
        ));
    }
    if !response.status().is_success()
        || response
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            != Some("audio/wav")
    {
        return Err(upstream_error("Neural TTS synthesis failed"));
    }

    let length = response.content_length();
    let mut result = (
        [(header::CONTENT_TYPE, "audio/wav")],
        Body::from_stream(response.bytes_stream()),
    )
        .into_response();
    if let Some(length) = length {
        result
            .headers_mut()
            .insert(header::CONTENT_LENGTH, length.into());
    }
    Ok(result)
}

async fn synthesize_stream(
    State(gateway): State<Gateway>,
    Json(request): Json<TtsRequest>,
) -> Result<Response, GatewayError> {
    let response = gateway
        .client
        .post(format!("{}/synthesize/stream", gateway.tts_origin))
        .json(&request)
        .send()
        .await
        .map_err(|_| upstream_error("Neural TTS unavailable"))?;
    if response.status() == StatusCode::BAD_REQUEST {
        return Err(GatewayError(
            StatusCode::BAD_REQUEST,
            "Invalid synthesis request",
        ));
    }
    if !response.status().is_success()
        || response
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            != Some("audio/pcm")
    {
        return Err(upstream_error("Neural TTS synthesis failed"));
    }

    let sample_rate = response
        .headers()
        .get("x-sample-rate")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("24000")
        .to_string();
    let channels = response
        .headers()
        .get("x-channels")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("1")
        .to_string();

    let mut result = (
        [(header::CONTENT_TYPE, "audio/pcm")],
        Body::from_stream(response.bytes_stream()),
    )
        .into_response();
    if let Ok(val) = sample_rate.parse() {
        result.headers_mut().insert("x-sample-rate", val);
    }
    if let Ok(val) = channels.parse() {
        result.headers_mut().insert("x-channels", val);
    }
    Ok(result)
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct ThreadListQuery {
    thread_id: Option<String>,
}

async fn list_threads(
    Query(query): Query<ThreadListQuery>,
) -> Result<Json<Vec<T3Thread>>, GatewayError> {
    if let Some(id) = query.thread_id.as_deref() {
        validate_thread_id(id)?;
    }
    run_local("Could not list T3 threads", move || {
        if let Some(id) = query.thread_id {
            t3::list_threads_in_thread_project(&id)
        } else {
            t3::list_threads()
        }
    })
    .await
    .map(Json)
}

fn validate_thread_id(id: &str) -> Result<(), GatewayError> {
    if id.is_empty()
        || id.len() > 128
        || id.starts_with('-')
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'))
    {
        return Err(GatewayError(StatusCode::BAD_REQUEST, "Invalid thread ID"));
    }
    Ok(())
}

async fn send(
    State(gateway): State<Gateway>,
    Json(request): Json<SendRequest>,
) -> Result<Response, GatewayError> {
    if request.text.trim().is_empty() {
        return Err(GatewayError(
            StatusCode::BAD_REQUEST,
            "Message text is required",
        ));
    }
    let aliases = gateway.orch.lock().unwrap().config.project_aliases.clone();
    if let Some(intent) = NewThreadIntent::parse(&request.text) {
        let text = intent.project_and_prompt.to_owned();
        let intent = run_local("Could not resolve T3 project", move || {
            let intent = NewThreadIntent {
                project_and_prompt: &text,
            };
            Ok(t3::resolve_new_thread(intent, &aliases))
        })
        .await?;
        if let Some(spoken_error) = intent.spoken_error() {
            return Ok((
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({ "error": spoken_error, "spokenError": spoken_error })),
            )
                .into_response());
        }
        if let NewThread::Matched { project, prompt } = intent {
            let response = run_local("Could not start T3 thread", move || {
                t3::start_thread_in_project(&project.target, &prompt)
            })
            .await?;
            gateway
                .orch
                .lock()
                .unwrap()
                .suppress_next_read_aloud(response.thread_id.clone(), None);
            return Ok(Json(response).into_response());
        }
    }
    let (selected, last_project_id) = {
        let state = gateway.orch.lock().unwrap();
        (
            state.selected_thread_id().map(str::to_owned),
            state.last_project_id.clone(),
        )
    };
    let thread_id = match request.thread_id.or(selected) {
        Some(id) => Some(id),
        None => run_local("Could not list T3 threads", t3::list_threads)
            .await?
            .into_iter()
            .next()
            .map(|thread| thread.id),
    };
    let Some(thread_id) = thread_id else {
        let project_id = last_project_id
            .or_else(t3::latest_project_id)
            .ok_or(GatewayError(
                StatusCode::NOT_FOUND,
                "No T3 thread or project is available",
            ))?;
        let text = request.text.clone();
        let response = run_local("Could not start T3 thread", move || {
            t3::start_thread_in_project(&project_id, &text)
        })
        .await?;
        gateway
            .orch
            .lock()
            .unwrap()
            .suppress_next_read_aloud(response.thread_id.clone(), None);
        return Ok(Json(response).into_response());
    };
    validate_thread_id(&thread_id)?;
    let baseline_thread_id = thread_id.clone();
    let baseline = run_local("Could not read T3 thread", move || {
        Ok(t3::show_thread(&baseline_thread_id, 1)
            .ok()
            .map(|detail| detail.thread))
    })
    .await
    .ok()
    .flatten();
    let response = run_local("Could not send T3 message", move || {
        t3::send_mobile_message(thread_id, &request.text, request.mode)
    })
    .await?;
    gateway
        .orch
        .lock()
        .unwrap()
        .suppress_next_read_aloud(response.thread_id.clone(), baseline);
    Ok(Json(response).into_response())
}

async fn thread_detail(
    Query(query): Query<ThreadQuery>,
) -> Result<Json<MobileThreadDetail>, GatewayError> {
    validate_thread_id(&query.id)?;
    run_local("Could not read T3 thread", move || {
        let mut detail = t3::show_thread(&query.id, 50)?;
        let latest = detail
            .messages
            .iter()
            .rposition(|message| message.role == "assistant");
        let current_reply = orchestrator::matching_assistant_message(
            &detail.messages,
            detail.thread.latest_run_id.as_deref(),
        );
        let latest_summary = latest.map(|index| {
            orchestrator::format_latest_reply(&detail.thread, &detail.messages[index])
        });
        let failed = detail.thread.status == "failed";
        let spoken_summary = (orchestrator::finished(&detail.thread)
            && (current_reply.is_some() || failed))
            .then(|| {
                let title = orchestrator::completion_title(&detail.thread, None);
                let markdown = current_reply.map_or("", |message| message.text.as_str());
                format_spoken_summary(title, markdown, failed)
            });
        Ok(MobileThreadDetail {
            thread_id: query.id,
            thread: detail.thread,
            latest_assistant_message: latest.map(|index| detail.messages.swap_remove(index)),
            spoken_summary,
            latest_summary,
        })
    })
    .await
    .map(Json)
}

async fn read_config(State(gateway): State<Gateway>) -> Json<VoiceSettings> {
    Json(gateway.orch.lock().unwrap().config.voice_settings())
}

async fn patch_config(
    State(gateway): State<Gateway>,
    Json(patch): Json<VoiceSettingsPatch>,
) -> Result<Json<VoiceSettings>, GatewayError> {
    run_local("Could not save settings", move || {
        let mut state = gateway.orch.lock().unwrap();
        state.update_config(
            &gateway.orch,
            ConfigPatch {
                voice: patch,
                ..ConfigPatch::default()
            },
            &gateway.config_path,
        )?;
        Ok(state.config.voice_settings())
    })
    .await
    .map(Json)
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::to_bytes;
    use axum::http::Method;
    use serde_json::Value;
    use tower::ServiceExt;
    use voice_core::protocol::ListeningState;

    const TOKEN: &str = "test-mobile-token";

    fn test_gateway(config: AppConfig, config_path: PathBuf) -> Gateway {
        Gateway {
            orch: std::sync::Arc::new(std::sync::Mutex::new(orchestrator::test_state(
                ListeningState::Stopped,
                config,
            ))),
            config_path,
            tts_origin: TTS_ORIGIN.into(),
            client: reqwest::Client::builder().no_proxy().build().unwrap(),
        }
    }

    fn test_router(gateway: Gateway) -> Router {
        router(gateway, token_digest(TOKEN).unwrap())
    }

    async fn request(
        app: &Router,
        method: Method,
        path: &str,
        auth: Option<&str>,
        body: Option<&str>,
    ) -> Response {
        let mut request = Request::builder().method(method).uri(path);
        if let Some(auth) = auth {
            request = request.header(header::AUTHORIZATION, auth);
        }
        if body.is_some() {
            request = request.header(header::CONTENT_TYPE, "application/json");
        }
        app.clone()
            .oneshot(
                request
                    .body(body.map_or_else(Body::empty, |s| Body::from(s.to_owned())))
                    .unwrap(),
            )
            .await
            .unwrap()
    }

    async fn response_json(response: Response) -> Value {
        let bytes = to_bytes(response.into_body(), MAX_JSON).await.unwrap();
        serde_json::from_slice(&bytes).unwrap()
    }

    #[tokio::test]
    async fn new_thread_without_a_prompt_returns_spoken_error_before_using_selected_thread() {
        let config = AppConfig {
            project_aliases: std::collections::HashMap::from([(
                "voice parser sample project".into(),
                "/projects/sample".into(),
            )]),
            ..AppConfig::default()
        };
        let app = test_router(test_gateway(config, PathBuf::new()));
        let response = request(
            &app,
            Method::POST,
            "/mobile/t3/send",
            Some("Bearer test-mobile-token"),
            Some(r#"{"threadId":"--invalid","text":"new thread in voice parser sample project","mode":"auto"}"#),
        )
        .await;
        assert_eq!(response.status(), StatusCode::UNPROCESSABLE_ENTITY);
        assert_eq!(
            response_json(response).await["spokenError"],
            "Say a prompt after the project name to start a new thread."
        );
    }

    #[tokio::test]
    async fn requires_bearer_auth_on_every_mobile_route_before_body_parsing() {
        let dir = tempfile::tempdir().unwrap();
        let app = test_router(test_gateway(
            AppConfig::default(),
            dir.path().join("config.json"),
        ));
        for (method, path) in [
            (Method::GET, "/mobile/health"),
            (Method::POST, "/mobile/stt"),
            (Method::POST, "/mobile/tts"),
            (Method::GET, "/mobile/t3/threads"),
            (Method::POST, "/mobile/t3/send"),
            (Method::GET, "/mobile/t3/thread"),
            (Method::GET, "/mobile/config"),
            (Method::POST, "/mobile/config"),
            (Method::GET, "/mobile/unknown"),
        ] {
            for auth in [None, Some("Bearer wrong"), Some("Basic test-mobile-token")] {
                let response = request(&app, method.clone(), path, auth, None).await;
                assert_eq!(response.status(), StatusCode::UNAUTHORIZED, "{path}");
                assert_eq!(response.headers()[header::WWW_AUTHENTICATE], "Bearer");
            }
        }

        let response = request(
            &app,
            Method::GET,
            "/mobile/config",
            Some("bEaReR test-mobile-token"),
            None,
        )
        .await;
        assert_eq!(response.status(), StatusCode::OK);
        let duplicate = Request::builder()
            .uri("/mobile/config")
            .header(header::AUTHORIZATION, "Bearer test-mobile-token")
            .header(header::AUTHORIZATION, "Bearer test-mobile-token")
            .body(Body::empty())
            .unwrap();
        assert_eq!(
            app.oneshot(duplicate).await.unwrap().status(),
            StatusCode::UNAUTHORIZED
        );
    }

    #[tokio::test]
    async fn config_reads_and_patches_only_voice_settings() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        let config = AppConfig {
            input_device: Some("Built-in Microphone".into()),
            locked_thread_id: Some("locked-thread".into()),
            ..AppConfig::default()
        };
        let app = test_router(test_gateway(config, path.clone()));
        let auth = Some("Bearer test-mobile-token");
        let response = request(&app, Method::GET, "/mobile/config", auth, None).await;
        let before = response_json(response).await;
        assert_eq!(before["triggerSend"], "go on, mate");
        assert_eq!(before["aliasesSend"], json!([]));
        assert_eq!(before["triggerReadAloud"], "read aloud");
        assert_eq!(before["aliasesReadAloud"], json!([]));
        assert_eq!(before["silenceMs"], 700);
        assert!(before.get("whisperServerUrl").is_none());
        assert!(before.get("lockedThreadId").is_none());

        let response = request(
            &app,
            Method::POST,
            "/mobile/config",
            auth,
            Some(r#"{"triggerSend":"  now send  ","aliasesSend":["[BLANK_AUDIO] grow old, mate!", "GROW OLD MATE"],"triggerReadAloud":"  say it  ","aliasesReadAloud":["repeat it!", "REPEAT IT"],"silenceMs":2900,"inputDevice":null}"#),
        )
        .await;
        assert_eq!(response.status(), StatusCode::OK);
        let after = response_json(response).await;
        assert_eq!(after["triggerSend"], "now send");
        assert_eq!(after["aliasesSend"], json!(["grow old, mate"]));
        assert_eq!(after["triggerReadAloud"], "say it");
        assert_eq!(after["aliasesReadAloud"], json!(["repeat it"]));
        assert_eq!(after["triggerStop"], before["triggerStop"]);
        assert_eq!(after["silenceMs"], 2500);
        let stored: AppConfig = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
        assert_eq!(stored.input_device.as_deref(), Some("Built-in Microphone"));
        assert_eq!(stored.locked_thread_id.as_deref(), Some("locked-thread"));
        assert_eq!(stored.silence_ms, 2500);
        assert_eq!(
            response_json(request(&app, Method::GET, "/mobile/config", auth, None).await).await,
            after
        );
    }

    #[tokio::test]
    async fn health_probes_whisper_health_and_reports_availability_fields() {
        let dir = tempfile::tempdir().unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let whisper_server_url = format!("http://{}/api/inference", listener.local_addr().unwrap());
        let mock = Router::new().route("/api/health", get(|| async { StatusCode::OK }));
        let server = tokio::spawn(async move { axum::serve(listener, mock).await.unwrap() });
        let config = AppConfig {
            whisper_server_url,
            ..AppConfig::default()
        };
        let app = test_router(test_gateway(config, dir.path().join("config.json")));
        let response = request(
            &app,
            Method::GET,
            "/mobile/health",
            Some("Bearer test-mobile-token"),
            None,
        )
        .await;
        assert_eq!(response.status(), StatusCode::OK);
        let health = response_json(response).await;
        assert_eq!(health["ok"], true);
        assert_eq!(health["appVersion"], include_str!("../VERSION").trim());
        assert_eq!(health["whisperReachable"], true);
        assert!(health["neuralTtsReachable"].is_boolean());
        assert!(health["t3Available"].is_boolean());
        server.abort();
    }

    #[tokio::test]
    async fn transcribes_raw_wav_with_custom_prompt_and_separate_wav_size_limit() {
        let dir = tempfile::tempdir().unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let config = AppConfig {
            whisper_server_url: format!("http://{}/inference", listener.local_addr().unwrap()),
            whisper_model_path: dir
                .path()
                .join("unavailable-model.bin")
                .display()
                .to_string(),
            ..AppConfig::default()
        };
        let mock = Router::new().route(
            "/inference",
            post(|body: Bytes| async move {
                for expected in [b"name=\"prompt\"".as_slice(), b"custom & prompt", b"RIFF"] {
                    assert!(body.windows(expected.len()).any(|bytes| bytes == expected));
                }
                Json(json!({"text":"caption"}))
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, mock).await.unwrap() });
        let app = test_router(test_gateway(config, dir.path().join("config.json")));
        let wav = voice_core::wav::encode_wav_16k(&[0.1; 40_000]).unwrap();
        assert!(wav.len() > MAX_JSON);
        let request = Request::post("/mobile/stt?barge_in=true&prompt=custom+%26+prompt")
            .header(header::AUTHORIZATION, "Bearer test-mobile-token")
            .header(header::CONTENT_TYPE, "audio/wav")
            .body(Body::from(wav))
            .unwrap();
        let response = app.oneshot(request).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response_json(response).await["text"], "caption");
        server.abort();
    }

    #[tokio::test]
    async fn streams_wav_response_and_forwards_qwen_payload() {
        let dir = tempfile::tempdir().unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut gateway = test_gateway(AppConfig::default(), dir.path().join("config.json"));
        gateway.tts_origin = format!("http://{}", listener.local_addr().unwrap());
        let wav = voice_core::wav::encode_wav_16k(&[0.1; 64]).unwrap();
        let expected = wav.clone();
        let mock = Router::new().route(
            "/synthesize",
            post(move |Json(request): Json<TtsRequest>| async move {
                assert_eq!(request.text, "Hello.");
                assert_eq!(request.voice.as_deref(), Some("aiden"));
                assert_eq!(request.accent.as_deref(), Some("en-us"));
                assert_eq!(request.style.as_deref(), Some("conversational"));
                assert_eq!(request.speed, Some(1.05));
                ([(header::CONTENT_TYPE, "audio/wav")], wav)
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, mock).await.unwrap() });
        let app = test_router(gateway);
        let response = request(
            &app,
            Method::POST,
            "/mobile/tts",
            Some("Bearer test-mobile-token"),
            Some(r#"{"text":"Hello.","voice":"aiden","accent":"en-us","style":"conversational","speed":1.05}"#),
        ).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()[header::CONTENT_TYPE], "audio/wav");
        assert_eq!(
            to_bytes(response.into_body(), MAX_WAV).await.unwrap(),
            expected
        );
        server.abort();
    }

    #[test]
    fn token_is_persisted_as_private_random_hex_and_symlinks_are_rejected() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config/gateway-token");
        let token = load_or_create_token(&path).unwrap();
        let saved = fs::read_to_string(&path).unwrap();
        assert_eq!(saved.trim_end().len(), 64);
        assert!(
            saved
                .trim_end()
                .bytes()
                .all(|byte| byte.is_ascii_hexdigit())
        );
        assert_eq!(token_digest(saved.trim_end()).unwrap(), token);
        assert_eq!(fs::metadata(&path).unwrap().mode() & 0o777, 0o600);
        assert_eq!(load_or_create_token(&path).unwrap(), token);
        let link = dir.path().join("symlink");
        std::os::unix::fs::symlink(&path, &link).unwrap();
        assert!(load_or_create_token(&link).is_err());
        fs::set_permissions(&path, Permissions::from_mode(0o644)).unwrap();
        assert!(load_or_create_token(&path).is_err());
    }

    #[test]
    fn accepts_only_loopback_addresses() {
        assert!(loopback_addr(DEFAULT_ADDR).is_ok());
        assert!(loopback_addr("[::1]:8180").is_ok());
        assert!(loopback_addr("0.0.0.0:8180").is_err());
        assert!(loopback_addr("[::]:8180").is_err());
    }
}
