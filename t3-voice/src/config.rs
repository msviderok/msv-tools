use anyhow::Result;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use voice_core::commands::{TriggerCommand, add_alias};
use voice_core::protocol::{VoiceSettings, VoiceSettingsPatch, default_trigger_read_aloud};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppConfig {
    pub trigger_send: String,
    pub trigger_steer: String,
    pub trigger_clear: String,
    pub trigger_mute: String,
    pub trigger_unmute: String,
    #[serde(default = "default_trigger_stop")]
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
    #[serde(default = "default_auto_mute_after_send")]
    pub auto_mute_after_send: bool,
    #[serde(default = "default_read_aloud_on_complete")]
    pub read_aloud_on_complete: bool,
    #[serde(default = "default_true")]
    pub auto_follow_active_thread: bool,
    pub whisper_server_url: String,
    pub whisper_model_path: String,
    pub input_device: Option<String>,
    pub locked_thread_id: Option<String>,
    #[serde(default)]
    pub project_aliases: HashMap<String, String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConfigPatch {
    #[serde(flatten)]
    pub voice: VoiceSettingsPatch,
    pub auto_mute_after_send: Option<bool>,
    pub read_aloud_on_complete: Option<bool>,
    pub auto_follow_active_thread: Option<bool>,
    #[serde(default, deserialize_with = "present_input_device")]
    pub input_device: Option<Option<String>>,
}

fn present_input_device<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<Option<Option<String>>, D::Error> {
    Option::<String>::deserialize(deserializer).map(Some)
}

fn default_trigger_stop() -> String {
    "stop, mate".to_string()
}

fn default_auto_mute_after_send() -> bool {
    true
}

fn default_read_aloud_on_complete() -> bool {
    true
}

fn default_true() -> bool {
    true
}

impl Default for AppConfig {
    fn default() -> Self {
        let default_model = dirs::home_dir()
            .map(|h| h.join(".local/share/whisper/ggml-base.en.bin"))
            .unwrap_or_else(|| PathBuf::from("ggml-base.en.bin"))
            .to_string_lossy()
            .into_owned();

        let voice = VoiceSettings::default();
        Self {
            trigger_send: voice.trigger_send,
            trigger_steer: voice.trigger_steer,
            trigger_clear: voice.trigger_clear,
            trigger_mute: voice.trigger_mute,
            trigger_unmute: voice.trigger_unmute,
            trigger_stop: voice.trigger_stop,
            trigger_read_aloud: voice.trigger_read_aloud,
            aliases_send: voice.aliases_send,
            aliases_steer: voice.aliases_steer,
            aliases_clear: voice.aliases_clear,
            aliases_mute: voice.aliases_mute,
            aliases_unmute: voice.aliases_unmute,
            aliases_stop: voice.aliases_stop,
            aliases_read_aloud: voice.aliases_read_aloud,
            silence_ms: voice.silence_ms,
            auto_mute_after_send: default_auto_mute_after_send(),
            read_aloud_on_complete: default_read_aloud_on_complete(),
            auto_follow_active_thread: default_true(),
            whisper_server_url: "http://127.0.0.1:8178/inference".to_string(),
            whisper_model_path: default_model,
            input_device: None,
            locked_thread_id: std::env::var("T3CODE_THREAD_ID").ok(),
            project_aliases: HashMap::new(),
        }
    }
}

impl AppConfig {
    pub fn config_path() -> PathBuf {
        dirs::config_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join("voice-control")
            .join("config.json")
    }

    pub fn load() -> Self {
        fs::read_to_string(Self::config_path())
            .ok()
            .and_then(|raw| serde_json::from_str(&raw).ok())
            .unwrap_or_default()
    }

    pub fn save(&self) -> Result<()> {
        self.save_to(&Self::config_path())
    }

    pub(crate) fn save_to(&self, path: &Path) -> Result<()> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let json = serde_json::to_string_pretty(self)?;
        let staging = path.with_extension(format!("{}.tmp", std::process::id()));
        if let Err(err) = fs::write(&staging, json).and_then(|_| fs::rename(&staging, path)) {
            let _ = fs::remove_file(staging);
            return Err(err.into());
        }
        Ok(())
    }

    pub fn voice_settings(&self) -> VoiceSettings {
        VoiceSettings {
            trigger_send: self.trigger_send.clone(),
            trigger_steer: self.trigger_steer.clone(),
            trigger_clear: self.trigger_clear.clone(),
            trigger_mute: self.trigger_mute.clone(),
            trigger_unmute: self.trigger_unmute.clone(),
            trigger_stop: self.trigger_stop.clone(),
            trigger_read_aloud: self.trigger_read_aloud.clone(),
            aliases_send: self.aliases_send.clone(),
            aliases_steer: self.aliases_steer.clone(),
            aliases_clear: self.aliases_clear.clone(),
            aliases_mute: self.aliases_mute.clone(),
            aliases_unmute: self.aliases_unmute.clone(),
            aliases_stop: self.aliases_stop.clone(),
            aliases_read_aloud: self.aliases_read_aloud.clone(),
            silence_ms: self.silence_ms,
        }
    }

    pub fn aliases(&self, command: TriggerCommand) -> &[String] {
        match command {
            TriggerCommand::Send => &self.aliases_send,
            TriggerCommand::Steer => &self.aliases_steer,
            TriggerCommand::Clear => &self.aliases_clear,
            TriggerCommand::Mute => &self.aliases_mute,
            TriggerCommand::Unmute => &self.aliases_unmute,
            TriggerCommand::Stop => &self.aliases_stop,
            TriggerCommand::ReadAloud => &self.aliases_read_aloud,
        }
    }

    pub fn aliases_mut(&mut self, command: TriggerCommand) -> &mut Vec<String> {
        match command {
            TriggerCommand::Send => &mut self.aliases_send,
            TriggerCommand::Steer => &mut self.aliases_steer,
            TriggerCommand::Clear => &mut self.aliases_clear,
            TriggerCommand::Mute => &mut self.aliases_mute,
            TriggerCommand::Unmute => &mut self.aliases_unmute,
            TriggerCommand::Stop => &mut self.aliases_stop,
            TriggerCommand::ReadAloud => &mut self.aliases_read_aloud,
        }
    }

    pub fn apply_patch(&mut self, patch: ConfigPatch) {
        for (current, update) in [
            (&mut self.trigger_send, patch.voice.trigger_send),
            (&mut self.trigger_steer, patch.voice.trigger_steer),
            (&mut self.trigger_clear, patch.voice.trigger_clear),
            (&mut self.trigger_mute, patch.voice.trigger_mute),
            (&mut self.trigger_unmute, patch.voice.trigger_unmute),
            (&mut self.trigger_stop, patch.voice.trigger_stop),
            (&mut self.trigger_read_aloud, patch.voice.trigger_read_aloud),
        ] {
            if let Some(trimmed) = update.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                *current = trimmed.to_owned();
            }
        }
        for (command, update) in [
            (TriggerCommand::Send, patch.voice.aliases_send),
            (TriggerCommand::Steer, patch.voice.aliases_steer),
            (TriggerCommand::Clear, patch.voice.aliases_clear),
            (TriggerCommand::Mute, patch.voice.aliases_mute),
            (TriggerCommand::Unmute, patch.voice.aliases_unmute),
            (TriggerCommand::Stop, patch.voice.aliases_stop),
            (TriggerCommand::ReadAloud, patch.voice.aliases_read_aloud),
        ] {
            if let Some(update) = update {
                let aliases = self.aliases_mut(command);
                aliases.clear();
                for phrase in update {
                    add_alias(aliases, &phrase);
                }
            }
        }
        if let Some(silence_ms) = patch.voice.silence_ms {
            self.silence_ms = silence_ms.clamp(300, 2500) as u64;
        }
        if let Some(enabled) = patch.auto_mute_after_send {
            self.auto_mute_after_send = enabled;
        }
        if let Some(enabled) = patch.read_aloud_on_complete {
            self.read_aloud_on_complete = enabled;
        }
        if let Some(enabled) = patch.auto_follow_active_thread {
            self.auto_follow_active_thread = enabled;
        }
        if let Some(device) = patch.input_device {
            self.input_device = device;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_follow_defaults_on_and_persists_config_patches() {
        let config = AppConfig::default();
        assert!(config.auto_follow_active_thread);

        let mut legacy = serde_json::to_value(config).unwrap();
        legacy
            .as_object_mut()
            .unwrap()
            .remove("auto_follow_active_thread");
        let mut config: AppConfig = serde_json::from_value(legacy).unwrap();
        assert!(config.auto_follow_active_thread);

        for enabled in [false, true] {
            let patch = serde_json::from_value(serde_json::json!({
                "autoFollowActiveThread": enabled,
            }))
            .unwrap();
            config.apply_patch(patch);
            let loaded: AppConfig =
                serde_json::from_value(serde_json::to_value(&config).unwrap()).unwrap();
            assert_eq!(loaded.auto_follow_active_thread, enabled);
        }
    }

    #[test]
    fn partial_config_update_preserves_fields_and_persists() {
        let mut config = AppConfig {
            locked_thread_id: Some("existing-thread".into()),
            input_device: Some("Existing microphone".into()),
            trigger_clear: "clear now".into(),
            ..AppConfig::default()
        };
        let patch = serde_json::from_str(
            r#"{"triggerSend":"  send now  ","triggerElaborate":"  more detail  ","aliasesElaborate":["read full"],"triggerClear":"  ","silenceMs":2900,"autoMuteAfterSend":false,"readAloudOnComplete":false}"#,
        )
        .unwrap();
        config.apply_patch(patch);
        assert_eq!(config.input_device.as_deref(), Some("Existing microphone"));
        let patch = serde_json::from_str(r#"{"inputDevice":null}"#).unwrap();
        config.apply_patch(patch);

        let path =
            std::env::temp_dir().join(format!("voice-config-test-{}.json", std::process::id()));
        config.save_to(&path).unwrap();
        let raw = fs::read_to_string(&path).unwrap();
        fs::remove_file(path).unwrap();
        let loaded: AppConfig = serde_json::from_str(&raw).unwrap();
        assert_eq!(loaded.trigger_send, "send now");
        assert!(!raw.contains("elaborate"));
        assert_eq!(loaded.trigger_clear, "clear now");
        assert_eq!(loaded.locked_thread_id.as_deref(), Some("existing-thread"));
        assert_eq!(loaded.silence_ms, 2500);
        assert!(!loaded.auto_mute_after_send);
        assert!(!loaded.read_aloud_on_complete);
        assert_eq!(loaded.input_device, None);
    }

    #[test]
    fn auto_mute_defaults_to_enabled_for_new_and_legacy_configs() {
        let config = AppConfig::default();
        assert!(config.auto_mute_after_send);

        let mut legacy = serde_json::to_value(config).unwrap();
        legacy
            .as_object_mut()
            .unwrap()
            .remove("auto_mute_after_send");
        let loaded: AppConfig = serde_json::from_value(legacy).unwrap();
        assert!(loaded.auto_mute_after_send);
    }

    #[test]
    fn read_aloud_defaults_to_enabled_for_new_and_legacy_configs() {
        let config = AppConfig::default();
        assert!(config.read_aloud_on_complete);

        let mut legacy = serde_json::to_value(config).unwrap();
        legacy
            .as_object_mut()
            .unwrap()
            .remove("read_aloud_on_complete");
        let loaded: AppConfig = serde_json::from_value(legacy).unwrap();
        assert!(loaded.read_aloud_on_complete);
    }

    #[test]
    fn disabled_auto_mute_survives_config_round_trip() {
        let config = AppConfig {
            auto_mute_after_send: false,
            ..AppConfig::default()
        };
        let saved = serde_json::to_string_pretty(&config).unwrap();
        let loaded: AppConfig = serde_json::from_str(&saved).unwrap();
        assert!(!loaded.auto_mute_after_send);
    }

    #[test]
    fn loads_active_settings_from_configs_with_retired_fields() {
        let mut legacy = serde_json::to_value(AppConfig::default()).unwrap();
        legacy["trigger_elaborate"] = serde_json::json!("more detail");
        legacy["aliases_elaborate"] = serde_json::json!(["read full"]);
        legacy["hotkey"] = serde_json::json!("Double-Fn");
        legacy["t3_mcp_endpoint"] = serde_json::json!("http://127.0.0.1:3773/mcp");
        legacy["t3_mcp_token"] = serde_json::Value::Null;
        legacy["trigger_send"] = serde_json::json!("send now");

        let loaded: AppConfig = serde_json::from_value(legacy).unwrap();
        assert_eq!(loaded.trigger_send, "send now");
        assert!(
            !serde_json::to_string(&loaded)
                .unwrap()
                .contains("elaborate")
        );
    }
}
