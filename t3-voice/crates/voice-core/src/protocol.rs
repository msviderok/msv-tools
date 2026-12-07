use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ListeningState {
    Stopped,
    Listening,
    Muted,
}

impl ListeningState {
    pub fn label(&self) -> &'static str {
        match self {
            ListeningState::Stopped => "Stopped",
            ListeningState::Listening => "Listening",
            ListeningState::Muted => "Muted (Standby)",
        }
    }
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpokenSummary {
    pub id: u64,
    pub thread_id: String,
    pub run_id: String,
    pub text: String,
    #[serde(default)]
    pub manual: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SoundCueKind {
    StartListening,
    StopListening,
    Mute,
    Unmute,
    Send,
    Clear,
    StopSpeaking,
    ReadAloud,
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SoundCueEvent {
    pub id: u64,
    pub kind: SoundCueKind,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct T3Thread {
    pub id: String,
    pub title: String,
    pub status: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ThreadDetail {
    pub thread: ThreadStatus,
    pub messages: Vec<ThreadMessage>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThreadStatus {
    pub title: Option<String>,
    pub status: String,
    pub latest_run_id: Option<String>,
    pub active_run_id: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThreadMessage {
    pub role: String,
    pub run_id: Option<String>,
    pub text: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SendMode {
    Auto,
    Steer,
}

impl SendMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            SendMode::Auto => "auto",
            SendMode::Steer => "steer",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VoiceSettings {
    pub trigger_send: String,
    pub trigger_steer: String,
    pub trigger_clear: String,
    pub trigger_mute: String,
    pub trigger_unmute: String,
    pub trigger_stop: String,
    #[serde(default = "default_trigger_read_aloud")]
    pub trigger_read_aloud: String,
    #[serde(default)]
    pub aliases_send: Vec<String>,
    #[serde(default)]
    pub aliases_steer: Vec<String>,
    #[serde(default)]
    pub aliases_clear: Vec<String>,
    #[serde(default)]
    pub aliases_mute: Vec<String>,
    #[serde(default)]
    pub aliases_unmute: Vec<String>,
    #[serde(default)]
    pub aliases_stop: Vec<String>,
    #[serde(default)]
    pub aliases_read_aloud: Vec<String>,
    pub silence_ms: u64,
}

pub fn default_trigger_read_aloud() -> String {
    "read aloud".into()
}

impl Default for VoiceSettings {
    fn default() -> Self {
        Self {
            trigger_send: "go on, mate".into(),
            trigger_steer: "steer".into(),
            trigger_clear: "scratch that".into(),
            trigger_mute: "mute".into(),
            trigger_unmute: "unmute".into(),
            trigger_stop: "stop, mate".into(),
            trigger_read_aloud: default_trigger_read_aloud(),
            aliases_send: Vec::new(),
            aliases_steer: Vec::new(),
            aliases_clear: Vec::new(),
            aliases_mute: Vec::new(),
            aliases_unmute: Vec::new(),
            aliases_stop: Vec::new(),
            aliases_read_aloud: Vec::new(),
            silence_ms: 700,
        }
    }
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct VoiceSettingsPatch {
    pub trigger_send: Option<String>,
    pub trigger_steer: Option<String>,
    pub trigger_clear: Option<String>,
    pub trigger_mute: Option<String>,
    pub trigger_unmute: Option<String>,
    pub trigger_stop: Option<String>,
    pub trigger_read_aloud: Option<String>,
    pub aliases_send: Option<Vec<String>>,
    pub aliases_steer: Option<Vec<String>>,
    pub aliases_clear: Option<Vec<String>>,
    pub aliases_mute: Option<Vec<String>>,
    pub aliases_unmute: Option<Vec<String>>,
    pub aliases_stop: Option<Vec<String>>,
    pub aliases_read_aloud: Option<Vec<String>>,
    pub silence_ms: Option<i64>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HealthResponse {
    #[serde(default)]
    pub app_version: String,
    pub ok: bool,
    pub whisper_reachable: bool,
    pub neural_tts_reachable: bool,
    pub t3_available: bool,
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct SttQuery {
    #[serde(default)]
    pub barge_in: bool,
    pub prompt: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct SttResponse {
    pub text: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct TtsRequest {
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub engine: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub voice: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub accent: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub style: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speed: Option<f64>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SendRequest {
    pub thread_id: Option<String>,
    pub text: String,
    pub mode: SendMode,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SendResponse {
    pub thread_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub run_id: Option<String>,
    pub status: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ThreadQuery {
    pub id: String,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileThreadDetail {
    pub thread_id: String,
    pub thread: ThreadStatus,
    pub latest_assistant_message: Option<ThreadMessage>,
    pub spoken_summary: Option<String>,
    pub latest_summary: Option<String>,
}
