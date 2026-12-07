use std::sync::{Arc, Mutex};
use std::time::Duration;

use voice_core::commands::{self, VoiceAction};
use voice_core::protocol::VoiceSettings;
use voice_core::vad::{AudioSegment, SpeechEpoch, TARGET_SAMPLE_RATE, Vad, is_speech_suppressed};
use voice_core::{summary, wav};

uniffi::setup_scaffolding!();

const FRAME_SAMPLES: usize = TARGET_SAMPLE_RATE as usize / 50;

#[derive(uniffi::Record)]
pub struct VoiceTriggerConfig {
    pub trigger_send: String,
    pub trigger_steer: String,
    pub trigger_clear: String,
    pub trigger_mute: String,
    pub trigger_unmute: String,
    pub trigger_stop: String,
    pub silence_ms: u64,
    #[uniffi(default = [])]
    pub aliases_send: Vec<String>,
    #[uniffi(default = [])]
    pub aliases_steer: Vec<String>,
    #[uniffi(default = [])]
    pub aliases_clear: Vec<String>,
    #[uniffi(default = [])]
    pub aliases_mute: Vec<String>,
    #[uniffi(default = [])]
    pub aliases_unmute: Vec<String>,
    #[uniffi(default = [])]
    pub aliases_stop: Vec<String>,
    #[uniffi(default = "read aloud")]
    pub trigger_read_aloud: String,
    #[uniffi(default = [])]
    pub aliases_read_aloud: Vec<String>,
}

impl From<VoiceTriggerConfig> for VoiceSettings {
    fn from(config: VoiceTriggerConfig) -> Self {
        Self {
            trigger_send: config.trigger_send,
            trigger_steer: config.trigger_steer,
            trigger_clear: config.trigger_clear,
            trigger_mute: config.trigger_mute,
            trigger_unmute: config.trigger_unmute,
            trigger_stop: config.trigger_stop,
            aliases_send: config.aliases_send,
            aliases_steer: config.aliases_steer,
            aliases_clear: config.aliases_clear,
            aliases_mute: config.aliases_mute,
            aliases_unmute: config.aliases_unmute,
            aliases_stop: config.aliases_stop,
            trigger_read_aloud: config.trigger_read_aloud,
            aliases_read_aloud: config.aliases_read_aloud,
            silence_ms: config.silence_ms,
        }
    }
}

#[derive(uniffi::Record)]
pub struct AudioSegmentPayload {
    pub wav_bytes: Vec<u8>,
    pub speech_epoch: u64,
    pub barge_in: bool,
}

impl From<AudioSegment> for AudioSegmentPayload {
    fn from(segment: AudioSegment) -> Self {
        Self {
            wav_bytes: wav::encode_wav_16k(&segment.samples)
                .expect("bounded PCM can be encoded into an in-memory WAV"),
            speech_epoch: segment.speech_epoch,
            barge_in: is_speech_suppressed(segment.speech_epoch),
        }
    }
}

#[derive(uniffi::Record)]
pub struct PcmPushResult {
    pub input_level: f32,
    pub segments: Vec<AudioSegmentPayload>,
}

#[derive(Debug, PartialEq, Eq, uniffi::Enum)]
pub enum SendMode {
    Auto,
    Steer,
}

#[derive(Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ReadAloudMode {
    Default,
    Skip,
}

impl From<commands::ReadAloudMode> for ReadAloudMode {
    fn from(mode: commands::ReadAloudMode) -> Self {
        match mode {
            commands::ReadAloudMode::Default => Self::Default,
            commands::ReadAloudMode::Skip => Self::Skip,
        }
    }
}

#[derive(Debug, PartialEq, Eq, uniffi::Enum)]
pub enum SoundCueKind {
    Mute,
    Unmute,
    Send,
    Clear,
    StopListening,
    StopSpeaking,
    ReadAloud,
}

#[derive(Debug, PartialEq, Eq, uniffi::Enum)]
pub enum TranscriptAction {
    Ignored,
    Appended { buffer: String },
    Send { text: String, mode: SendMode },
    Clear,
    Mute,
    Unmute,
    StopListening,
    StopSpeaking,
    ReadAloud,
}

#[derive(Debug, PartialEq, Eq, uniffi::Record)]
pub struct TranscriptOutcome {
    pub action: TranscriptAction,
    pub sound_cue: Option<SoundCueKind>,
    pub read_aloud: Option<ReadAloudMode>,
}

impl TranscriptOutcome {
    fn new(action: TranscriptAction, sound_cue: Option<SoundCueKind>) -> Self {
        Self {
            action,
            sound_cue,
            read_aloud: None,
        }
    }
}

struct EngineState {
    vad: Vad,
    config: VoiceSettings,
    transcript_buffer: String,
    elapsed: Duration,
    speech_epoch: SpeechEpoch,
    stop_speaking_requested: bool,
    muted: bool,
}

impl EngineState {
    fn send(
        &mut self,
        text: String,
        mode: SendMode,
        read_aloud: commands::ReadAloudMode,
    ) -> TranscriptOutcome {
        self.transcript_buffer.clear();
        TranscriptOutcome {
            action: TranscriptAction::Send { text, mode },
            sound_cue: Some(SoundCueKind::Send),
            read_aloud: Some(read_aloud.into()),
        }
    }
}

#[derive(uniffi::Object)]
pub struct VoiceEngine {
    state: Mutex<EngineState>,
}

#[uniffi::export]
impl VoiceEngine {
    #[uniffi::constructor]
    pub fn new(config: VoiceTriggerConfig) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(EngineState {
                vad: Vad::new(config.silence_ms),
                config: config.into(),
                transcript_buffer: String::new(),
                elapsed: Duration::ZERO,
                speech_epoch: SpeechEpoch::default(),
                stop_speaking_requested: false,
                muted: false,
            }),
        })
    }

    pub fn update_config(&self, config: VoiceTriggerConfig) {
        let mut state = self.state.lock().unwrap();
        state.vad.set_silence_ms(config.silence_ms);
        state.config = config.into();
    }

    /// Call at playback start and after playback has stopped and drained.
    pub fn set_speaking(&self, speaking: bool) {
        let mut state = self.state.lock().unwrap();
        let previous = state.speech_epoch.current();
        state.speech_epoch.set_suppressed(speaking);
        let current = state.speech_epoch.current();
        if current != previous {
            state.stop_speaking_requested = false;
            let elapsed = state.elapsed;
            state.vad.push_i16(&[], elapsed, current);
        }
    }

    pub fn is_speaking(&self) -> bool {
        is_speech_suppressed(self.state.lock().unwrap().speech_epoch.current())
    }

    /// Feed mono 16 kHz input. The level reflects the most recent frame.
    pub fn push_pcm_i16(&self, samples: Vec<i16>) -> PcmPushResult {
        let mut state = self.state.lock().unwrap();
        let epoch = state.speech_epoch.current();
        let mut segments = Vec::new();
        if samples.is_empty() {
            let elapsed = state.elapsed;
            state.vad.push_i16(&[], elapsed, epoch);
        }
        for frame in samples.chunks(FRAME_SAMPLES) {
            state.elapsed += Duration::from_nanos(
                frame.len() as u64 * (1_000_000_000 / u64::from(TARGET_SAMPLE_RATE)),
            );
            let elapsed = state.elapsed;
            if let Some(segment) = state.vad.push_i16(frame, elapsed, epoch) {
                segments.push(segment.into());
            }
        }
        PcmPushResult {
            input_level: state.vad.input_level(),
            segments,
        }
    }

    pub fn flush_segment(&self) -> Option<AudioSegmentPayload> {
        self.state.lock().unwrap().vad.flush().map(Into::into)
    }

    pub fn process_transcript(
        &self,
        text: String,
        speech_epoch: u64,
        barge_in: bool,
    ) -> TranscriptOutcome {
        let mut state = self.state.lock().unwrap();
        if speech_epoch != state.speech_epoch.current()
            || barge_in != is_speech_suppressed(speech_epoch)
        {
            return TranscriptOutcome::new(TranscriptAction::Ignored, None);
        }
        if barge_in {
            if !state.stop_speaking_requested && commands::is_stop_speaking_command(&text) {
                state.stop_speaking_requested = true;
                return TranscriptOutcome::new(
                    TranscriptAction::StopSpeaking,
                    Some(SoundCueKind::StopSpeaking),
                );
            }
            return TranscriptOutcome::new(TranscriptAction::Ignored, None);
        }

        match commands::process_chunk(&text, &state.transcript_buffer, state.muted, &state.config) {
            VoiceAction::NoOp => TranscriptOutcome::new(TranscriptAction::Ignored, None),
            VoiceAction::Append(text) => {
                let buffer = &mut state.transcript_buffer;
                buffer.truncate(buffer.trim_end().len());
                if !buffer.is_empty() {
                    buffer.push(' ');
                }
                buffer.push_str(&text);
                TranscriptOutcome::new(
                    TranscriptAction::Appended {
                        buffer: buffer.clone(),
                    },
                    None,
                )
            }
            VoiceAction::SendAuto { prompt, read_aloud } => {
                state.send(prompt, SendMode::Auto, read_aloud)
            }
            VoiceAction::SendSteer { prompt, read_aloud } => {
                state.send(prompt, SendMode::Steer, read_aloud)
            }
            VoiceAction::Clear => {
                state.transcript_buffer.clear();
                TranscriptOutcome::new(TranscriptAction::Clear, Some(SoundCueKind::Clear))
            }
            VoiceAction::Mute => {
                state.muted = true;
                TranscriptOutcome::new(TranscriptAction::Mute, Some(SoundCueKind::Mute))
            }
            VoiceAction::Unmute => {
                state.muted = false;
                TranscriptOutcome::new(TranscriptAction::Unmute, Some(SoundCueKind::Unmute))
            }
            VoiceAction::ReadAloud => {
                TranscriptOutcome::new(TranscriptAction::ReadAloud, Some(SoundCueKind::ReadAloud))
            }
            VoiceAction::Stop => TranscriptOutcome::new(
                TranscriptAction::StopListening,
                Some(SoundCueKind::StopListening),
            ),
        }
    }

    pub fn get_buffer(&self) -> String {
        self.state.lock().unwrap().transcript_buffer.clone()
    }

    pub fn set_buffer(&self, text: String) {
        self.state.lock().unwrap().transcript_buffer = text;
    }

    pub fn clear_buffer(&self) {
        self.state.lock().unwrap().transcript_buffer.clear();
    }

    pub fn reset_vad(&self) {
        let mut state = self.state.lock().unwrap();
        state.vad = Vad::new(state.config.silence_ms);
        state.elapsed = Duration::ZERO;
    }
}

#[uniffi::export]
pub fn format_spoken_summary(
    thread_title: Option<String>,
    markdown: String,
    failed: bool,
) -> String {
    summary::format_spoken_summary(thread_title.as_deref(), &markdown, failed)
}

#[uniffi::export]
pub fn default_trigger_config() -> VoiceTriggerConfig {
    let VoiceSettings {
        trigger_send,
        trigger_steer,
        trigger_clear,
        trigger_mute,
        trigger_unmute,
        trigger_stop,
        aliases_send,
        aliases_steer,
        aliases_clear,
        aliases_mute,
        aliases_unmute,
        aliases_stop,
        trigger_read_aloud,
        aliases_read_aloud,
        silence_ms,
    } = VoiceSettings::default();
    VoiceTriggerConfig {
        trigger_send,
        trigger_steer,
        trigger_clear,
        trigger_mute,
        trigger_unmute,
        trigger_stop,
        aliases_send,
        aliases_steer,
        aliases_clear,
        aliases_mute,
        aliases_unmute,
        aliases_stop,
        trigger_read_aloud,
        aliases_read_aloud,
        silence_ms,
    }
}

#[uniffi::export]
pub fn clean_learned_phrase(heard: String) -> String {
    commands::clean_learned_phrase(&heard)
}

#[cfg(test)]
mod tests;
