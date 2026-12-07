use crate::audio::{self, AudioCapture, AudioSegment};
use crate::config::{AppConfig, ConfigPatch};
use crate::error_reporter::{self, Cooldown, Notification};
use crate::stt;
use crate::t3::{self, SendMode, T3Thread};
use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, mpsc};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use voice_core::commands::{self, ReadAloudMode, TriggerCommand, VoiceAction};
use voice_core::new_thread::{NewThread, NewThreadIntent};
use voice_core::{
    summary,
    vad::{SpeechEpoch, is_speech_suppressed},
};

use voice_core::protocol::{ListeningState, SoundCueEvent, SoundCueKind, SpokenSummary};

struct PendingReadAloud {
    mode: ReadAloudMode,
    baseline: Option<t3::ThreadStatus>,
}

type CapturedSegment = (u64, AudioSegment);

pub struct OrchestratorState {
    pub state: ListeningState,
    pub config: AppConfig,
    pub transcript_buffer: String,
    pub status_message: String,
    pub event_log: Vec<String>,
    pub threads: Vec<T3Thread>,
    pub focused_thread_id: Option<String>,
    pub active_project: Option<String>,
    active_window_revision: u64,
    pub input_devices: Vec<String>,
    active_capture: Option<AudioCapture>,
    segment_sender: Option<mpsc::Sender<CapturedSegment>>,
    capture_revision: u64,
    learning_capture: bool,
    pub last_notification: Option<Notification>,
    last_spoken_summary: Option<SpokenSummary>,
    last_spoken_error: Option<SpokenSummary>,
    pub last_sound_cue: Option<SoundCueEvent>,
    sound_cue_id: u64,
    last_thread_title: Option<(String, String)>,
    pub last_project_id: Option<String>,
    summary_id: u64,
    pub speech_suppressed: bool,
    pub stop_speaking_seq: u64,
    speech_epoch: Arc<SpeechEpoch>,
    next_read_aloud: HashMap<String, PendingReadAloud>,
    sends_in_flight: usize,
    send_revision: u64,
    summary_watch_revision: u64,
    summary_watcher: Option<std::thread::Thread>,
    pub report_cooldown: Cooldown,
}

impl OrchestratorState {
    fn emit_sound_cue(&mut self, kind: SoundCueKind) {
        self.sound_cue_id += 1;
        self.last_sound_cue = Some(SoundCueEvent {
            id: self.sound_cue_id,
            kind,
        });
    }

    pub fn set_speaking(&mut self, speaking: bool) {
        self.speech_suppressed = speaking;
        self.speech_epoch.set_suppressed(speaking);
    }

    fn handle_barge_in(&mut self, raw_text: &str) {
        if self.speech_suppressed && commands::is_stop_speaking_command(raw_text) {
            self.stop_speaking_seq += 1;
            self.speech_suppressed = false;
            // Keep captured audio out of dictation until Swift stops playback and drains output.
            self.push_log("⏹ Stopped reading via voice");
            self.emit_sound_cue(SoundCueKind::StopSpeaking);
        }
    }

    fn begin_listening(&mut self, segment_sender: mpsc::Sender<CapturedSegment>) -> bool {
        if self.state != ListeningState::Stopped {
            return false;
        }
        self.state = ListeningState::Listening;
        self.status_message = "Starting microphone...".to_string();
        self.segment_sender = Some(segment_sender);
        self.emit_sound_cue(SoundCueKind::StartListening);
        true
    }

    fn stop_listening(&mut self) {
        if self.state != ListeningState::Stopped {
            self.emit_sound_cue(SoundCueKind::StopListening);
        }
        self.active_capture.take();
        self.segment_sender = None;
        self.capture_revision += 1;
        self.state = ListeningState::Stopped;
        self.status_message = "Stopped — microphone released".to_string();
    }

    fn set_muted(&mut self, muted: bool) {
        match (self.state, muted) {
            (ListeningState::Listening, true) => {
                self.state = ListeningState::Muted;
                self.status_message = format!(
                    "Muted (Standby) — say \"{}\" to resume",
                    self.config.trigger_unmute
                );
                self.emit_sound_cue(SoundCueKind::Mute);
            }
            (ListeningState::Muted, false) => {
                self.state = ListeningState::Listening;
                self.status_message = "Listening resumed".to_string();
                self.emit_sound_cue(SoundCueKind::Unmute);
            }
            _ => {}
        }
    }

    // Both callers represent an explicit clear request, including when the buffer is empty.
    fn clear_buffer(&mut self) {
        self.transcript_buffer.clear();
        self.status_message = "Buffer cleared".to_string();
        self.emit_sound_cue(SoundCueKind::Clear);
    }

    pub fn input_level(&self) -> f32 {
        self.active_capture
            .as_ref()
            .map_or(0.0, AudioCapture::input_level)
    }

    pub fn update_config(
        &mut self,
        orch: &SharedOrchestrator,
        patch: ConfigPatch,
        path: &Path,
    ) -> anyhow::Result<()> {
        let mut config = self.config.clone();
        let target = self.target_thread_id().map(str::to_owned);
        let auto_follow = patch.auto_follow_active_thread;
        config.apply_patch(patch);
        match auto_follow {
            Some(true) => config.locked_thread_id = None,
            Some(false) if config.locked_thread_id.is_none() => {
                config.locked_thread_id.clone_from(&target);
            }
            _ => {}
        }
        config.save_to(path)?;
        let audio_changed = config.input_device != self.config.input_device
            || config.silence_ms != self.config.silence_ms;
        self.config = config;
        self.retarget_watcher(target);
        if audio_changed {
            self.restart_capture(orch);
        }
        Ok(())
    }

    pub fn selected_thread_id(&self) -> Option<&str> {
        self.config.locked_thread_id.as_deref().or_else(|| {
            self.focused_thread_id
                .as_deref()
                .filter(|id| self.threads.iter().any(|thread| thread.id == *id))
        })
    }

    fn target_thread_id(&self) -> Option<&str> {
        self.selected_thread_id()
            .or_else(|| self.threads.first().map(|thread| thread.id.as_str()))
    }

    fn retarget_watcher(&mut self, previous: Option<String>) {
        if self.target_thread_id() != previous.as_deref() {
            if let Some(previous) = previous {
                self.next_read_aloud.remove(&previous);
            }
            self.summary_watch_revision += 1;
            self.wake_watcher();
        }
    }

    pub fn wake_watcher(&self) {
        if let Some(watcher) = &self.summary_watcher {
            watcher.unpark();
        }
    }

    pub fn suppress_next_read_aloud(
        &mut self,
        thread_id: String,
        baseline: Option<t3::ThreadStatus>,
    ) {
        self.next_read_aloud.insert(
            thread_id,
            PendingReadAloud {
                mode: ReadAloudMode::Skip,
                baseline,
            },
        );
        self.wake_watcher();
    }

    pub fn set_focused_thread(&mut self, thread_id: Option<String>) {
        let previous = self.target_thread_id().map(str::to_owned);
        self.focused_thread_id = thread_id;
        self.retarget_watcher(previous);
    }

    fn replace_threads(&mut self, mut threads: Vec<T3Thread>) {
        if let Some(id) = self.config.locked_thread_id.as_deref()
            && !threads.iter().any(|thread| thread.id == id)
            && let Some(locked) = self.threads.iter().find(|thread| thread.id == id)
        {
            threads.push(locked.clone());
        }
        let previous = self.target_thread_id().map(str::to_owned);
        self.threads = threads;
        self.retarget_watcher(previous);
    }

    pub fn lock_thread_manually(&mut self, thread_id: &str, path: &Path) -> anyhow::Result<()> {
        let previous = self.target_thread_id().map(str::to_owned);
        let mut config = self.config.clone();
        config.auto_follow_active_thread = false;
        config.locked_thread_id = Some(thread_id.to_owned());
        config.save_to(path)?;
        self.config = config;
        self.retarget_watcher(previous);
        self.status_message = format!(
            "Locked thread {}",
            thread_id.chars().take(8).collect::<String>()
        );
        Ok(())
    }

    pub fn restart_capture(&mut self, orch: &SharedOrchestrator) {
        if self.learning_capture {
            return;
        }
        let Some(segment_sender) = self.segment_sender.clone() else {
            return;
        };
        self.active_capture.take();
        self.capture_revision += 1;
        let revision = self.capture_revision;

        let orch_status = Arc::clone(orch);
        let status_cb = Arc::new(move |message| {
            if let Ok(mut g) = orch_status.lock()
                && g.capture_revision == revision
                && g.state == ListeningState::Listening
            {
                g.status_message = message;
            }
        });
        let orch_error = Arc::clone(orch);
        self.active_capture = Some(audio::start_capture(
            self.config.input_device.clone(),
            self.config.silence_ms,
            move |segment| {
                let _ = segment_sender.send((revision, segment));
            },
            Arc::clone(&self.speech_epoch),
            status_cb,
            move |err| {
                let current = orch_error.lock().unwrap().capture_revision == revision;
                if current {
                    error_reporter::report(&orch_error, "Audio device error", err, None);
                }
            },
        ));
    }

    pub fn push_log(&mut self, entry: impl Into<String>) {
        self.event_log.push(entry.into());
        if self.event_log.len() > 40 {
            let excess = self.event_log.len() - 40;
            self.event_log.drain(..excess);
        }
    }

    fn publish_speech(&mut self, thread_id: &str, run_id: String, text: String, manual: bool) {
        self.summary_id += 1;
        self.last_spoken_summary = Some(SpokenSummary {
            id: self.summary_id,
            thread_id: thread_id.to_owned(),
            run_id,
            text,
            manual,
        });
    }

    pub fn latest_speech(&self) -> Option<&SpokenSummary> {
        [
            self.last_spoken_summary.as_ref(),
            self.last_spoken_error.as_ref(),
        ]
        .into_iter()
        .flatten()
        .max_by_key(|speech| speech.id)
    }

    fn reject_new_thread(&mut self, spoken_error: String) {
        self.status_message.clone_from(&spoken_error);
        self.push_log(spoken_error.clone());
        self.summary_id += 1;
        self.last_spoken_error = Some(SpokenSummary {
            id: self.summary_id,
            thread_id: self.target_thread_id().unwrap_or_default().to_owned(),
            run_id: String::new(),
            text: spoken_error,
            manual: true,
        });
    }

    fn select_started_thread(&mut self, thread: T3Thread, project: String, path: &Path) {
        let previous = self.target_thread_id().map(str::to_owned);
        self.config.locked_thread_id = Some(thread.id.clone());
        self.config.auto_follow_active_thread = false;
        self.last_project_id = Some(project);
        if !self.threads.iter().any(|existing| existing.id == thread.id) {
            self.threads.insert(0, thread);
        }
        self.retarget_watcher(previous);
        // The CLI already accepted the send. Keep the new target in memory if saving fails.
        if let Err(error) = self.config.save_to(path) {
            self.push_log(format!("Could not save thread selection: {error:#}"));
        }
    }

    fn thread_title(&self, thread_id: &str) -> Option<&str> {
        self.last_thread_title
            .as_ref()
            .filter(|(id, _)| id == thread_id)
            .map(|(_, title)| title.as_str())
            .or_else(|| {
                self.threads
                    .iter()
                    .find(|thread| thread.id == thread_id && thread.title != "Untitled thread")
                    .map(|thread| thread.title.as_str())
            })
    }

    fn record_successful_send(&mut self, via: &str, prompt: &str, original_buffer: &str) {
        if let Some(new_text) = self.transcript_buffer.strip_prefix(original_buffer) {
            self.transcript_buffer = new_text.trim_start().to_owned();
        }
        let entry = format!("✓ Sent via {via}: {prompt}");
        self.status_message =
            if self.config.auto_mute_after_send && self.state == ListeningState::Listening {
                self.state = ListeningState::Muted;
                format!(
                    "Sent — auto-muted (say \"{}\" to resume)",
                    self.config.trigger_unmute
                )
            } else {
                entry.clone()
            };
        self.push_log(entry);
        self.emit_sound_cue(SoundCueKind::Send);
    }
}

pub type SharedOrchestrator = Arc<Mutex<OrchestratorState>>;

pub fn refresh_project_threads(orch: &SharedOrchestrator, project: &str) -> anyhow::Result<()> {
    let project = project.trim();
    anyhow::ensure!(!project.is_empty(), "Missing T3 project");
    let revision = {
        let mut state = orch.lock().unwrap();
        state.active_window_revision += 1;
        state.active_window_revision
    };
    let threads = t3::list_threads_for_project(Some(project))?;
    let mut state = orch.lock().unwrap();
    if state.active_window_revision == revision {
        state.active_project = Some(project.to_owned());
        state.replace_threads(threads);
    }
    Ok(())
}

pub fn new_orchestrator() -> SharedOrchestrator {
    let config = AppConfig::load();
    let devices_result = audio::list_input_devices();
    let threads_result = t3::list_threads();

    let orch = Arc::new(Mutex::new(OrchestratorState {
        state: ListeningState::Stopped,
        config,
        transcript_buffer: String::new(),
        status_message: "Ready — click Start Listening or use menu bar".to_string(),
        event_log: vec!["Ready".to_string()],
        threads: threads_result.as_ref().cloned().unwrap_or_default(),
        active_project: None,
        focused_thread_id: None,
        active_window_revision: 0,
        input_devices: devices_result.as_ref().cloned().unwrap_or_default(),
        active_capture: None,
        segment_sender: None,
        capture_revision: 0,
        learning_capture: false,
        last_notification: None,
        last_spoken_summary: None,
        last_spoken_error: None,
        last_sound_cue: None,
        // Keep cue IDs increasing when the daemon restarts under the menu bar app.
        sound_cue_id: current_timestamp(),
        last_project_id: t3::latest_project_id(),
        last_thread_title: None,
        // Keep speech IDs increasing when the daemon restarts under the menu bar app.
        summary_id: current_timestamp(),
        speech_suppressed: false,
        stop_speaking_seq: 0,
        speech_epoch: Arc::default(),
        next_read_aloud: HashMap::new(),
        sends_in_flight: 0,
        send_revision: 0,
        summary_watch_revision: 0,
        summary_watcher: None,
        report_cooldown: Cooldown::default(),
    }));
    if let Err(err) = devices_result {
        error_reporter::report(&orch, "Audio device error", format!("{err:#}"), None);
    }
    if let Err(err) = threads_result {
        error_reporter::report(&orch, "T3 refresh failed", format!("{err:#}"), None);
    }
    watch_thread_completions(Arc::clone(&orch));
    orch
}

fn current_timestamp() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

#[derive(Debug, PartialEq, Eq)]
enum ThreadCompletion {
    Skipped,
    Summary { run_id: String, text: String },
}

#[derive(Default)]
struct ThreadProgress {
    previous: Option<t3::ThreadStatus>,
    pending: bool,
    summarized_run: Option<String>,
}

impl ThreadProgress {
    fn observe(
        &mut self,
        detail: t3::ThreadDetail,
        cached_title: Option<&str>,
        mode: ReadAloudMode,
    ) -> Option<ThreadCompletion> {
        let current = &detail.thread;
        let finished = finished(current);
        if let Some(previous) = &self.previous {
            let was_active = matches!(
                previous.status.as_str(),
                "running" | "starting" | "preparing" | "queued"
            );
            let new_run =
                current.latest_run_id.is_some() && current.latest_run_id != previous.latest_run_id;
            if finished && (was_active || new_run) {
                self.pending =
                    current.latest_run_id.is_none() || current.latest_run_id != self.summarized_run;
            } else if !finished {
                self.pending = false;
            }
        }

        self.previous = Some(detail.thread);
        let current = self.previous.as_ref()?;
        if !self.pending {
            return None;
        }
        if mode == ReadAloudMode::Skip {
            self.pending = false;
            self.summarized_run.clone_from(&current.latest_run_id);
            return Some(ThreadCompletion::Skipped);
        }
        let message =
            matching_assistant_message(&detail.messages, current.latest_run_id.as_deref());
        let failed = current.status == "failed";
        if message.is_none() && !failed {
            return None;
        }

        self.pending = false;
        let title = completion_title(current, cached_title);
        let markdown = message.map_or("", |message| message.text.as_str());
        let text = summary::format_spoken_summary(title, markdown, failed);
        self.summarized_run = current
            .latest_run_id
            .clone()
            .or_else(|| message.and_then(|msg| msg.run_id.clone()));
        Some(ThreadCompletion::Summary {
            run_id: self.summarized_run.clone().unwrap_or_default(),
            text,
        })
    }
}

pub(crate) fn completion_title<'a>(
    status: &'a t3::ThreadStatus,
    cached: Option<&'a str>,
) -> Option<&'a str> {
    status
        .title
        .as_deref()
        .filter(|title| !title.trim().is_empty())
        .or(cached)
}

pub(crate) fn matching_assistant_message<'a>(
    messages: &'a [t3::ThreadMessage],
    run_id: Option<&str>,
) -> Option<&'a t3::ThreadMessage> {
    messages.iter().rev().find(|message| {
        message.role == "assistant" && run_id.is_none_or(|id| message.run_id.as_deref() == Some(id))
    })
}

pub(crate) fn finished(status: &t3::ThreadStatus) -> bool {
    matches!(
        status.status.as_str(),
        "idle" | "waiting" | "completed" | "failed"
    ) && status.active_run_id.is_none()
}

pub(crate) fn format_latest_reply(status: &t3::ThreadStatus, reply: &t3::ThreadMessage) -> String {
    let is_current_completion = finished(status)
        && status
            .latest_run_id
            .as_deref()
            .is_none_or(|id| reply.run_id.as_deref() == Some(id));
    let title = if is_current_completion {
        completion_title(status, None)
    } else {
        None
    };
    summary::format_spoken_summary(
        title,
        &reply.text,
        is_current_completion && status.status == "failed",
    )
}

fn publish_thread_completion(
    state: &mut OrchestratorState,
    progress: &mut ThreadProgress,
    thread_id: &str,
    detail: t3::ThreadDetail,
) {
    if finished(&detail.thread)
        && matching_assistant_message(&detail.messages, detail.thread.latest_run_id.as_deref())
            .is_some()
    {
        state.last_thread_title = completion_title(&detail.thread, state.thread_title(thread_id))
            .map(|title| (thread_id.to_owned(), title.to_owned()));
    }

    let mut mode = ReadAloudMode::Default;
    if let Some(pending) = state.next_read_aloud.get(thread_id) {
        mode = pending.mode;
        if let Some(baseline) = &pending.baseline {
            // A late assistant message from before the send cannot consume its one-shot mode.
            if finished(baseline)
                && finished(&detail.thread)
                && baseline.latest_run_id.is_some()
                && baseline.latest_run_id == detail.thread.latest_run_id
            {
                progress.previous = Some(detail.thread);
                progress.pending = false;
                return;
            }
            if progress.previous.is_none() {
                progress.previous = Some(baseline.clone());
            }
        }
    }

    match progress.observe(detail, state.thread_title(thread_id), mode) {
        Some(ThreadCompletion::Skipped) => {
            state.next_read_aloud.remove(thread_id);
            state.push_log("🔇 Skipped read-aloud for this turn");
        }
        Some(ThreadCompletion::Summary { run_id, text }) => {
            state.next_read_aloud.remove(thread_id);
            if state.config.read_aloud_on_complete {
                state.publish_speech(thread_id, run_id, text, false);
                state.push_log("🔊 Summary ready");
            }
        }
        None => {}
    }
}

fn watch_thread_completions(orch: SharedOrchestrator) {
    let mut state = orch.lock().unwrap();
    let watched_orch = Arc::clone(&orch);
    let watcher = std::thread::spawn(move || {
        let orch = watched_orch;
        let mut watched = None;
        let mut progress = ThreadProgress::default();
        loop {
            let (target, send_revision, sending) = {
                let g = orch.lock().unwrap();
                let target = g
                    .target_thread_id()
                    .map(|id| (id.to_owned(), g.summary_watch_revision));
                (target, g.send_revision, g.sends_in_flight > 0)
            };
            if target != watched {
                progress = ThreadProgress::default();
                watched = target;
            }
            if !sending
                && let Some((thread_id, revision)) = &watched
                && let Ok(detail) = t3::show_thread(thread_id, 4)
            {
                let mut g = orch.lock().unwrap();
                if g.target_thread_id() == Some(thread_id.as_str())
                    && g.summary_watch_revision == *revision
                    && g.send_revision == send_revision
                {
                    publish_thread_completion(&mut g, &mut progress, thread_id, detail);
                }
            }
            if watched.is_some() {
                std::thread::park_timeout(Duration::from_millis(2500));
            } else {
                std::thread::park();
            }
        }
    });
    state.summary_watcher = Some(watcher.thread().clone());
}

pub fn toggle_listening(orch: &SharedOrchestrator) {
    let current = orch.lock().unwrap().state;
    match current {
        ListeningState::Stopped => start_listening(orch),
        ListeningState::Listening | ListeningState::Muted => stop_listening(orch),
    }
}

pub fn toggle_mute(orch: &SharedOrchestrator) {
    let mut state = orch.lock().unwrap();
    let muted = state.state == ListeningState::Listening;
    state.set_muted(muted);
}

fn start_listening(orch: &SharedOrchestrator) {
    let (seg_tx, seg_rx) = mpsc::channel::<CapturedSegment>();
    {
        let mut guard = orch.lock().unwrap();
        if !guard.begin_listening(seg_tx) {
            return;
        }
        guard.restart_capture(orch);
    }

    // Spawn STT + command dispatch worker
    let orch_worker = Arc::clone(orch);
    std::thread::spawn(move || {
        while let Ok((capture_revision, segment)) = seg_rx.recv() {
            let barge_in = is_speech_suppressed(segment.speech_epoch);
            let cfg = {
                let g = orch_worker.lock().unwrap();
                if g.state == ListeningState::Stopped {
                    break;
                }
                if capture_revision != g.capture_revision
                    || segment.speech_epoch != g.speech_epoch.current()
                    || (barge_in && !g.speech_suppressed)
                {
                    continue;
                }
                g.config.clone()
            };

            match stt::transcribe(&segment.samples, &cfg, barge_in) {
                Ok(raw_text) => {
                    let mut g = orch_worker.lock().unwrap();
                    if g.state == ListeningState::Stopped {
                        break;
                    }
                    if segment.speech_epoch != g.speech_epoch.current()
                        || capture_revision != g.capture_revision
                    {
                        continue;
                    }
                    if barge_in {
                        g.handle_barge_in(&raw_text);
                        continue;
                    }
                    let is_muted = g.state == ListeningState::Muted;
                    let action = commands::process_chunk(
                        &raw_text,
                        &g.transcript_buffer,
                        is_muted,
                        &g.config.voice_settings(),
                    );
                    eprintln!(
                        "[STT] raw={:?} muted={} -> {:?}",
                        raw_text.trim(),
                        is_muted,
                        action
                    );
                    apply_action(&orch_worker, g, action, &raw_text);
                }
                Err(err) if barge_in => {
                    eprintln!("[STT] Barge-in transcription failed: {err:#}");
                }
                Err(err) => {
                    error_reporter::report(&orch_worker, "STT error", format!("{err:#}"), None);
                }
            }
        }
    });
}

pub fn record_learning_clip(
    orch: &SharedOrchestrator,
    duration: Duration,
) -> Option<anyhow::Result<(AppConfig, Vec<f32>)>> {
    let (config, capture) = {
        let mut state = orch.lock().unwrap();
        if state.learning_capture {
            return None;
        }
        state.learning_capture = true;
        state.capture_revision += 1;
        let capture = state.active_capture.take();
        (state.config.clone(), capture)
    };

    if let Some(capture) = capture {
        capture.stop_and_wait();
    }
    let clip = audio::record_clip(config.input_device.as_deref(), duration);

    let mut state = orch.lock().unwrap();
    state.learning_capture = false;
    state.restart_capture(orch);
    Some(clip.map(|samples| (config, samples)))
}

impl OrchestratorState {
    pub fn learn_alias(
        &mut self,
        command: TriggerCommand,
        heard: &str,
        save: bool,
        path: &Path,
    ) -> anyhow::Result<bool> {
        if !save {
            return Ok(false);
        }
        let mut config = self.config.clone();
        let added = commands::add_alias(config.aliases_mut(command), heard);
        if added {
            config.save_to(path)?;
            self.config = config;
        }
        Ok(added)
    }

    pub fn clear_aliases(&mut self, command: TriggerCommand, path: &Path) -> anyhow::Result<()> {
        if !self.config.aliases(command).is_empty() {
            let mut config = self.config.clone();
            config.aliases_mut(command).clear();
            config.save_to(path)?;
            self.config = config;
        }
        Ok(())
    }
}

pub fn stop_listening(orch: &SharedOrchestrator) {
    orch.lock().unwrap().stop_listening();
}

pub fn refresh_threads_and_devices(orch: &SharedOrchestrator) {
    let (project, revision) = {
        let g = orch.lock().unwrap();
        (g.active_project.clone(), g.active_window_revision)
    };
    let devices_result = audio::list_input_devices();
    let threads_res = t3::list_threads_for_project(project.as_deref());

    if let Ok(devices) = &devices_result {
        orch.lock().unwrap().input_devices = devices.clone();
    }
    match threads_res {
        Ok(list) => {
            let mut guard = orch.lock().unwrap();
            if guard.active_window_revision == revision && guard.active_project == project {
                guard.replace_threads(list);
                guard.status_message = format!("Refreshed ({} threads)", guard.threads.len());
            }
        }
        Err(err) => {
            error_reporter::report(orch, "T3 refresh failed", format!("{err:#}"), None);
        }
    }
    if let Err(err) = devices_result {
        error_reporter::report(orch, "Audio device error", format!("{err:#}"), None);
    }
}

pub fn clear_buffer(orch: &SharedOrchestrator) {
    orch.lock().unwrap().clear_buffer();
}

pub fn dispatch_prompt(orch: &SharedOrchestrator, prompt: String, mode: SendMode) {
    dispatch_prompt_with_options(
        orch,
        orch.lock().unwrap(),
        prompt,
        mode,
        ReadAloudMode::Default,
    );
}

fn dispatch_prompt_with_options(
    orch: &SharedOrchestrator,
    mut state: MutexGuard<'_, OrchestratorState>,
    prompt: String,
    mode: SendMode,
    read_aloud: ReadAloudMode,
) {
    let requested_thread = NewThreadIntent::parse(&prompt);
    let thread_id = state.target_thread_id().map(str::to_owned);
    let fallback_project_id = state.last_project_id.clone();
    let aliases = state.config.project_aliases.clone();
    let original_buffer = state.transcript_buffer.clone();
    let watch_revision = state.summary_watch_revision;
    // Keep the watcher from publishing a fast completion before the send result is recorded.
    state.sends_in_flight += 1;
    state.send_revision += 1;
    drop(state);

    let intent = requested_thread.map_or(NewThread::NotCommand, |intent| {
        t3::resolve_new_thread(intent, &aliases)
    });
    if let Some(spoken_error) = intent.spoken_error() {
        let mut state = orch.lock().unwrap();
        state.sends_in_flight -= 1;
        if state.transcript_buffer == original_buffer {
            state.transcript_buffer.clone_from(&prompt);
        }
        state.reject_new_thread(spoken_error.to_owned());
        state.wake_watcher();
        return;
    }

    let mut baseline = None;
    let mut started_thread = None;
    let mut sent_prompt = prompt.as_str();
    let mut start = |project: &str, message: &str| {
        t3::start_thread_in_project(project, message).map(|response| {
            started_thread = Some((
                T3Thread {
                    id: response.thread_id,
                    title: message.lines().next().unwrap_or_default().to_owned(),
                    status: response.status,
                },
                project.to_owned(),
            ));
            format!("t3 CLI (new thread in {project})")
        })
    };
    let result = if let NewThread::Matched { project, prompt } = &intent {
        sent_prompt = prompt;
        start(&project.target, prompt)
    } else if let Some(tid) = thread_id.as_deref() {
        // A run can finish before the watcher's first poll after selecting a thread.
        baseline = t3::show_thread(tid, 1).ok().map(|detail| detail.thread);
        t3::send_message(tid, &prompt, mode)
    } else if let Some(project_id) = fallback_project_id.or_else(t3::latest_project_id) {
        start(&project_id, &prompt)
    } else {
        Err(anyhow::anyhow!(
            "No T3 thread or project available — open a project in T3 Code"
        ))
    };
    let mut state = orch.lock().unwrap();
    state.sends_in_flight -= 1;
    state.wake_watcher();
    match result {
        Ok(via) => {
            eprintln!("[T3] Sent via {via}: {sent_prompt}");
            let active_thread_id = if let Some((thread, project)) = started_thread {
                let id = thread.id.clone();
                if matches!(intent, NewThread::Matched { .. }) {
                    state.select_started_thread(thread, project, &AppConfig::config_path());
                    Some(id)
                } else {
                    (state.summary_watch_revision == watch_revision).then_some(id)
                }
            } else if state.summary_watch_revision == watch_revision {
                thread_id
            } else {
                None
            };
            if let Some(thread_id) = active_thread_id {
                state.next_read_aloud.insert(
                    thread_id,
                    PendingReadAloud {
                        mode: read_aloud,
                        baseline,
                    },
                );
            }
            state.record_successful_send(&via, sent_prompt, &original_buffer);
        }
        Err(err) => {
            // A spoken send can include words from the final chunk that were never buffered.
            if state.transcript_buffer == original_buffer {
                state.transcript_buffer.clone_from(&prompt);
            }
            drop(state);
            error_reporter::report(orch, "T3 send failed", format!("{err:#}"), Some(prompt));
        }
    }
}

fn dispatch_read_aloud<'a>(
    orch: &'a SharedOrchestrator,
    mut state: MutexGuard<'a, OrchestratorState>,
    load_thread: impl FnOnce(Option<String>) -> Option<(String, t3::ThreadDetail)>,
) {
    let mut fetched = None;
    if state.last_spoken_summary.is_none() {
        let target = state.target_thread_id().map(str::to_owned);
        let capture_revision = state.capture_revision;
        drop(state);
        fetched = load_thread(target).and_then(|(thread_id, detail)| {
            let reply = matching_assistant_message(&detail.messages, None)?;
            let text = format_latest_reply(&detail.thread, reply);
            Some((thread_id, reply.run_id.clone().unwrap_or_default(), text))
        });
        state = orch.lock().unwrap();
        if state.state != ListeningState::Listening || state.capture_revision != capture_revision {
            return;
        }
    }

    let summary = state
        .last_spoken_summary
        .take()
        .map(|summary| (summary.thread_id, summary.run_id, summary.text))
        .or(fetched);
    let Some((thread_id, run_id, text)) = summary else {
        state.status_message = "Nothing to read aloud yet".into();
        state.push_log("Nothing to read aloud yet");
        return;
    };

    state.publish_speech(&thread_id, run_id, text, true);
    state.status_message = if state.config.auto_mute_after_send {
        state.state = ListeningState::Muted;
        format!(
            "Reading aloud — auto-muted (say \"{}\" to resume)",
            state.config.trigger_unmute
        )
    } else {
        "Reading aloud".into()
    };
    state.emit_sound_cue(SoundCueKind::ReadAloud);
}

fn load_read_aloud_thread(target: Option<String>) -> Option<(String, t3::ThreadDetail)> {
    let thread_id = match target {
        Some(id) => id,
        None => t3::list_threads().ok()?.into_iter().next()?.id,
    };
    let detail = t3::show_thread(&thread_id, 50).ok()?;
    Some((thread_id, detail))
}

fn apply_action(
    orch: &SharedOrchestrator,
    mut g: MutexGuard<'_, OrchestratorState>,
    action: VoiceAction,
    raw_text: &str,
) {
    match action {
        VoiceAction::Append(text) => {
            if !g.transcript_buffer.is_empty() {
                g.transcript_buffer.push(' ');
            }
            g.transcript_buffer.push_str(&text);
            g.status_message = format!("Heard: \"{text}\"");
            g.push_log(format!("• {text}"));
        }
        VoiceAction::SendAuto { prompt, read_aloud } => {
            dispatch_prompt_with_options(orch, g, prompt, SendMode::Auto, read_aloud);
        }
        VoiceAction::SendSteer { prompt, read_aloud } => {
            dispatch_prompt_with_options(orch, g, prompt, SendMode::Steer, read_aloud);
        }
        VoiceAction::Clear => g.clear_buffer(),
        VoiceAction::Mute => g.set_muted(true),
        VoiceAction::Unmute => g.set_muted(false),
        VoiceAction::ReadAloud => dispatch_read_aloud(orch, g, load_read_aloud_thread),
        VoiceAction::Stop => {
            g.stop_listening();
            g.push_log("⏹ Stopped via voice");
        }
        VoiceAction::NoOp => {
            let trimmed = raw_text.trim();
            if !trimmed.is_empty() {
                g.status_message = format!("Ignored: \"{trimmed}\"");
            }
        }
    }
}

#[cfg(test)]
pub(crate) fn test_state(state: ListeningState, config: AppConfig) -> OrchestratorState {
    OrchestratorState {
        state,
        config,
        transcript_buffer: "hello".into(),
        status_message: String::new(),
        event_log: Vec::new(),
        threads: Vec::new(),
        active_project: None,
        focused_thread_id: None,
        active_window_revision: 0,
        input_devices: Vec::new(),
        active_capture: None,
        segment_sender: None,
        capture_revision: 0,
        learning_capture: false,
        last_notification: None,
        last_spoken_summary: None,
        last_spoken_error: None,
        last_sound_cue: None,
        sound_cue_id: 0,
        last_thread_title: None,
        last_project_id: t3::latest_project_id(),
        summary_id: 0,
        speech_suppressed: false,
        stop_speaking_seq: 0,
        speech_epoch: Arc::default(),
        next_read_aloud: HashMap::new(),
        sends_in_flight: 0,
        send_revision: 0,
        summary_watch_revision: 0,
        summary_watcher: None,
        report_cooldown: Cooldown::default(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn learning_previews_persists_and_clears_only_the_selected_aliases() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        let config = AppConfig {
            aliases_steer: vec!["change course".into()],
            ..AppConfig::default()
        };
        let mut state = test_state(ListeningState::Listening, config);
        let command = TriggerCommand::ReadAloud;
        assert!(
            !state
                .learn_alias(command, "grow old, mate", false, &path)
                .unwrap()
        );
        assert!(!path.exists());
        assert!(
            state
                .learn_alias(command, "grow old, mate", true, &path)
                .unwrap()
        );
        assert!(
            !state
                .learn_alias(command, "GROW OLD MATE", true, &path)
                .unwrap()
        );
        let saved: AppConfig = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(saved.aliases_read_aloud, ["grow old, mate"]);
        state.clear_aliases(command, &path).unwrap();
        let saved: AppConfig = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert!(saved.aliases_read_aloud.is_empty());
        assert_eq!(saved.aliases_steer, ["change course"]);
        assert_eq!(state.transcript_buffer, "hello");
        assert_eq!(state.state, ListeningState::Listening);
        assert!(state.last_sound_cue.is_none());
    }

    fn auto_target_state() -> OrchestratorState {
        let mut state = test_state(
            ListeningState::Stopped,
            AppConfig {
                locked_thread_id: None,
                ..AppConfig::default()
            },
        );
        state.threads = ["latest", "focused"]
            .map(|id| T3Thread {
                id: id.into(),
                title: id.into(),
                status: "idle".into(),
            })
            .into();
        state
    }

    #[test]
    fn auto_target_prefers_focused_thread_and_retargets_watcher() {
        let mut state = auto_target_state();
        state.set_focused_thread(Some("focused".into()));
        assert_eq!(state.target_thread_id(), Some("focused"));
        assert_eq!(state.summary_watch_revision, 1);

        state.set_focused_thread(Some("focused".into()));
        assert_eq!(state.summary_watch_revision, 1);
    }

    #[test]
    fn explicit_lock_overrides_focused_thread() {
        let mut state = auto_target_state();
        state.config.locked_thread_id = Some("locked".into());
        state.set_focused_thread(Some("focused".into()));
        assert_eq!(state.target_thread_id(), Some("locked"));
        assert_eq!(state.summary_watch_revision, 0);
    }

    #[test]
    fn cleared_or_unknown_focus_falls_back_to_latest_thread() {
        let mut state = auto_target_state();
        for focus in [None, Some("unknown".into())] {
            state.set_focused_thread(Some("focused".into()));
            state.set_focused_thread(focus);
            assert_eq!(state.target_thread_id(), Some("latest"));
        }
        assert_eq!(state.summary_watch_revision, 4);
    }

    #[test]
    fn returning_to_a_thread_baselines_its_preexisting_reply() {
        let mut state = auto_target_state();
        state.set_focused_thread(Some("focused".into()));
        state.next_read_aloud.insert(
            "focused".into(),
            PendingReadAloud {
                mode: ReadAloudMode::Default,
                baseline: Some(thread_detail("idle", "1", None, &[]).thread),
            },
        );
        state.set_focused_thread(None);
        state.set_focused_thread(Some("focused".into()));

        let mut progress = ThreadProgress::default();
        let previous = thread_detail("completed", "2", None, &[("assistant", "2", "Old reply.")]);
        publish_thread_completion(&mut state, &mut progress, "focused", previous);
        assert!(state.last_spoken_summary.is_none());

        let next = thread_detail("completed", "3", None, &[("assistant", "3", "New reply.")]);
        publish_thread_completion(&mut state, &mut progress, "focused", next);
        let summary = state.last_spoken_summary.unwrap();
        assert_eq!(summary.thread_id, "focused");
        assert_eq!(summary.run_id, "3");
    }

    #[test]
    fn manual_lock_disables_auto_follow_even_for_the_current_thread() {
        let config = AppConfig {
            locked_thread_id: Some("selected".into()),
            ..AppConfig::default()
        };
        let mut state = test_state(ListeningState::Stopped, config);
        let path = std::env::temp_dir().join(format!(
            "voice-manual-lock-test-{}.json",
            std::process::id()
        ));
        state.lock_thread_manually("selected", &path).unwrap();
        let saved = std::fs::read_to_string(&path).unwrap();
        std::fs::remove_file(path).unwrap();
        let config: AppConfig = serde_json::from_str(&saved).unwrap();
        assert!(!config.auto_follow_active_thread);
        assert_eq!(config.locked_thread_id.as_deref(), Some("selected"));
        assert_eq!(state.summary_watch_revision, 0);
    }

    fn assert_sound_cue(state: &OrchestratorState, id: u64, kind: SoundCueKind) {
        assert_eq!(state.last_sound_cue, Some(SoundCueEvent { id, kind }));
    }

    #[test]
    fn read_aloud_replays_a_cached_summary_with_a_fresh_id() {
        for auto_mute in [false, true] {
            let config = AppConfig {
                read_aloud_on_complete: false,
                auto_mute_after_send: auto_mute,
                ..AppConfig::default()
            };
            let mut state = test_state(ListeningState::Listening, config);
            state.publish_speech("cached-thread", "1".into(), "Cached reply.".into(), false);
            let orch = Arc::new(Mutex::new(state));
            apply_action(
                &orch,
                orch.lock().unwrap(),
                VoiceAction::ReadAloud,
                "read aloud",
            );

            let state = orch.lock().unwrap();
            let summary = state.last_spoken_summary.as_ref().unwrap();
            assert_eq!(summary.id, 2);
            assert_eq!(summary.thread_id, "cached-thread");
            assert_eq!(summary.run_id, "1");
            assert_eq!(summary.text, "Cached reply.");
            assert!(summary.manual);
            assert_eq!(state.transcript_buffer, "hello");
            assert_eq!(
                state.state,
                if auto_mute {
                    ListeningState::Muted
                } else {
                    ListeningState::Listening
                }
            );
            assert_sound_cue(&state, 1, SoundCueKind::ReadAloud);
        }
    }

    #[test]
    fn read_aloud_can_fetch_a_reply_from_a_running_thread_with_an_empty_cache() {
        let mut state = auto_target_state();
        state.state = ListeningState::Listening;
        state.config.read_aloud_on_complete = false;
        state.set_focused_thread(Some("focused".into()));
        let orch = Arc::new(Mutex::new(state));
        dispatch_read_aloud(&orch, orch.lock().unwrap(), |target| {
            assert_eq!(target.as_deref(), Some("focused"));
            let mut detail = thread_detail(
                "running",
                "2",
                Some("2"),
                &[
                    ("assistant", "1", "**Earlier reply.**"),
                    ("user", "2", "Next request"),
                ],
            );
            detail.thread.title = Some("In progress".into());
            Some((target.unwrap(), detail))
        });

        let state = orch.lock().unwrap();
        let summary = state.last_spoken_summary.as_ref().unwrap();
        assert_eq!(summary.id, 1);
        assert_eq!(summary.thread_id, "focused");
        assert_eq!(summary.run_id, "1");
        assert_eq!(summary.text, "Earlier reply.");
        assert_sound_cue(&state, 1, SoundCueKind::ReadAloud);
    }

    #[test]
    fn read_aloud_without_a_cached_or_available_reply_keeps_listening() {
        let config = AppConfig {
            locked_thread_id: None,
            ..AppConfig::default()
        };
        let state = test_state(ListeningState::Listening, config);
        let orch = Arc::new(Mutex::new(state));
        dispatch_read_aloud(&orch, orch.lock().unwrap(), |target| {
            assert!(target.is_none());
            None
        });

        let state = orch.lock().unwrap();
        assert_eq!(state.state, ListeningState::Listening);
        assert_eq!(state.status_message, "Nothing to read aloud yet");
        assert_eq!(state.event_log, ["Nothing to read aloud yet"]);
        assert!(state.last_spoken_summary.is_none());
        assert!(state.last_sound_cue.is_none());
    }

    #[test]
    fn listening_transitions_emit_one_cue_each() {
        let mut state = test_state(ListeningState::Stopped, AppConfig::default());
        let (sender, _receiver) = mpsc::channel();
        assert!(state.begin_listening(sender.clone()));
        assert!(!state.begin_listening(sender));
        assert_sound_cue(&state, 1, SoundCueKind::StartListening);

        let orch = Arc::new(Mutex::new(state));
        toggle_mute(&orch);
        assert_sound_cue(&orch.lock().unwrap(), 2, SoundCueKind::Mute);
        apply_action(&orch, orch.lock().unwrap(), VoiceAction::Unmute, "unmute");
        assert_sound_cue(&orch.lock().unwrap(), 3, SoundCueKind::Unmute);
        apply_action(&orch, orch.lock().unwrap(), VoiceAction::Stop, "stop, mate");
        assert_sound_cue(&orch.lock().unwrap(), 4, SoundCueKind::StopListening);
        stop_listening(&orch);
        toggle_mute(&orch);
        assert_sound_cue(&orch.lock().unwrap(), 4, SoundCueKind::StopListening);
    }

    #[test]
    fn toggling_listen_from_standby_emits_stop_cue() {
        let orch = Arc::new(Mutex::new(test_state(
            ListeningState::Listening,
            AppConfig::default(),
        )));
        apply_action(&orch, orch.lock().unwrap(), VoiceAction::Mute, "mute");
        assert_sound_cue(&orch.lock().unwrap(), 1, SoundCueKind::Mute);
        toggle_mute(&orch);
        assert_sound_cue(&orch.lock().unwrap(), 2, SoundCueKind::Unmute);
        toggle_mute(&orch);
        toggle_listening(&orch);
        assert_sound_cue(&orch.lock().unwrap(), 4, SoundCueKind::StopListening);
    }

    #[test]
    fn explicit_clear_emits_a_cue_even_when_buffer_is_empty() {
        let orch = Arc::new(Mutex::new(test_state(
            ListeningState::Listening,
            AppConfig::default(),
        )));
        apply_action(
            &orch,
            orch.lock().unwrap(),
            VoiceAction::Clear,
            "scratch that",
        );
        assert!(orch.lock().unwrap().transcript_buffer.is_empty());
        assert_sound_cue(&orch.lock().unwrap(), 1, SoundCueKind::Clear);
        clear_buffer(&orch);
        assert_sound_cue(&orch.lock().unwrap(), 2, SoundCueKind::Clear);
    }

    fn thread_detail(
        status: &str,
        latest: &str,
        active: Option<&str>,
        messages: &[(&str, &str, &str)],
    ) -> t3::ThreadDetail {
        t3::ThreadDetail {
            thread: t3::ThreadStatus {
                title: None,
                status: status.into(),
                latest_run_id: Some(latest.into()),
                active_run_id: active.map(str::to_owned),
            },
            messages: messages
                .iter()
                .map(|&(role, run_id, text)| t3::ThreadMessage {
                    role: role.into(),
                    run_id: Some(run_id.into()),
                    text: text.into(),
                })
                .collect(),
        }
    }

    #[test]
    fn baselines_history_and_summarizes_a_fast_run_once() {
        let mut progress = ThreadProgress::default();
        let old = ("assistant", "1", "Old summary.");
        let new = ("assistant", "2", "**New summary.**");
        assert_eq!(
            progress.observe(
                thread_detail("idle", "1", None, &[old]),
                None,
                ReadAloudMode::Default
            ),
            None
        );
        let mut detail = thread_detail(
            "completed",
            "2",
            None,
            &[old, new, ("user", "2", "Ignore this.")],
        );
        detail.thread.title = Some("New title".into());
        assert_eq!(
            progress.observe(detail, Some("Cached title"), ReadAloudMode::Default),
            Some(ThreadCompletion::Summary {
                run_id: "2".into(),
                text: "New title is done. New summary.".into(),
            })
        );
        assert_eq!(
            progress.observe(
                thread_detail("idle", "2", None, &[old, new]),
                None,
                ReadAloudMode::Default
            ),
            None
        );
    }

    #[test]
    fn waits_for_the_matching_assistant_message_and_handles_failed_turns() {
        let mut progress = ThreadProgress::default();
        let old = ("assistant", "1", "Old summary.");
        assert_eq!(
            progress.observe(
                thread_detail("running", "2", Some("2"), &[old]),
                None,
                ReadAloudMode::Default
            ),
            None
        );
        assert_eq!(
            progress.observe(
                thread_detail("waiting", "2", None, &[old]),
                None,
                ReadAloudMode::Default
            ),
            None
        );
        assert_eq!(
            progress.observe(
                thread_detail("waiting", "2", None, &[("assistant", "2", "Done.")]),
                Some("Cached title"),
                ReadAloudMode::Default,
            ),
            Some(ThreadCompletion::Summary {
                run_id: "2".into(),
                text: "Cached title is done. Done.".into(),
            })
        );
        assert_eq!(
            progress.observe(
                thread_detail("failed", "3", None, &[old]),
                None,
                ReadAloudMode::Default
            ),
            Some(ThreadCompletion::Summary {
                run_id: "3".into(),
                text: "Task failed.".into(),
            })
        );
    }

    #[test]
    fn watcher_skips_one_completion_before_its_message_arrives() {
        let mut state = test_state(ListeningState::Muted, AppConfig::default());
        let mut progress = ThreadProgress::default();
        state.next_read_aloud.extend(["locked", "other"].map(|id| {
            (
                id.into(),
                PendingReadAloud {
                    mode: ReadAloudMode::Skip,
                    baseline: None,
                },
            )
        }));
        for detail in [
            thread_detail("idle", "1", None, &[]),
            thread_detail("running", "2", Some("2"), &[]),
            thread_detail("completed", "2", None, &[]),
            thread_detail("idle", "2", None, &[("assistant", "2", "Skip me.")]),
        ] {
            publish_thread_completion(&mut state, &mut progress, "locked", detail);
        }
        assert_eq!(progress.summarized_run.as_deref(), Some("2"));
        assert_eq!(state.next_read_aloud.len(), 1);
        assert!(state.next_read_aloud.contains_key("other"));
        assert_eq!(state.event_log, ["🔇 Skipped read-aloud for this turn"]);
        assert!(state.last_spoken_summary.is_none());
        assert_eq!(state.summary_id, 0);

        let next = thread_detail("completed", "3", None, &[("assistant", "3", "Read me.")]);
        publish_thread_completion(&mut state, &mut progress, "locked", next);
        let summary = state.last_spoken_summary.unwrap();
        assert_eq!(summary.id, 1);
        assert_eq!(summary.run_id, "3");
        assert!(summary.text.ends_with("Read me."));
    }

    #[test]
    fn watcher_skips_a_fast_turn_before_its_first_poll() {
        let mut state = test_state(ListeningState::Listening, AppConfig::default());
        state.next_read_aloud.insert(
            "locked".into(),
            PendingReadAloud {
                mode: ReadAloudMode::Skip,
                baseline: Some(thread_detail("idle", "1", None, &[]).thread),
            },
        );
        let mut progress = ThreadProgress::default();
        let detail = thread_detail("completed", "2", None, &[("assistant", "2", "Skip me.")]);
        publish_thread_completion(&mut state, &mut progress, "locked", detail);
        assert!(state.next_read_aloud.is_empty());
        assert!(state.last_spoken_summary.is_none());
        assert_eq!(progress.summarized_run.as_deref(), Some("2"));
    }

    #[test]
    fn barge_in_ignores_dictation_and_other_commands_while_listening_or_muted() {
        for mode in [ListeningState::Listening, ListeningState::Muted] {
            let mut state = test_state(mode, AppConfig::default());
            state.set_speaking(true);
            for phrase in [
                "add this text",
                "go on mate",
                "steer",
                "scratch that",
                "mute",
                "unmute",
            ] {
                state.handle_barge_in(phrase);
            }
            assert!(state.speech_suppressed);
            assert_eq!(state.stop_speaking_seq, 0);
            assert!(state.event_log.is_empty());
            assert!(state.last_sound_cue.is_none());

            state.handle_barge_in("ok, ok!");
            state.handle_barge_in("stop");
            assert!(!state.speech_suppressed);
            assert_eq!(state.stop_speaking_seq, 1);
            assert_sound_cue(&state, 1, SoundCueKind::StopSpeaking);
            assert_eq!(state.event_log, ["⏹ Stopped reading via voice"]);
            assert_eq!(state.transcript_buffer, "hello");
            assert_eq!(state.state, mode);
            assert!(is_speech_suppressed(state.speech_epoch.current()));
            state.set_speaking(false);
            assert!(!is_speech_suppressed(state.speech_epoch.current()));
        }
    }

    #[test]
    fn rejected_new_thread_keeps_the_full_draft_and_speaks_without_replacing_the_cached_reply() {
        let config = AppConfig {
            project_aliases: HashMap::from([(
                "voice parser sample project".into(),
                "/projects/sample".into(),
            )]),
            ..AppConfig::default()
        };
        let mut state = test_state(ListeningState::Listening, config);
        state.publish_speech("existing", "run-1".into(), "Earlier reply.".into(), false);
        let orch = Arc::new(Mutex::new(state));
        let command = "new thread in voice parser sample project";
        dispatch_prompt(&orch, command.into(), SendMode::Auto);

        let state = orch.lock().unwrap();
        let spoken_error = "Say a prompt after the project name to start a new thread.";
        assert_eq!(state.state, ListeningState::Listening);
        assert_eq!(state.transcript_buffer, command);
        assert_eq!(state.status_message, spoken_error);
        assert_eq!(state.event_log, [spoken_error]);
        assert!(state.last_sound_cue.is_none());
        let speech = state.latest_speech().unwrap();
        assert_eq!(speech.text, spoken_error);
        assert!(speech.manual);
        assert_eq!(
            state.last_spoken_summary.as_ref().unwrap().text,
            "Earlier reply."
        );
    }

    #[test]
    fn started_thread_switches_and_persists_selection_across_project_refreshes() {
        let mut state = test_state(
            ListeningState::Listening,
            AppConfig {
                locked_thread_id: Some("previous".into()),
                ..AppConfig::default()
            },
        );
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        state.select_started_thread(
            T3Thread {
                id: "new".into(),
                title: "Fix audio".into(),
                status: "started".into(),
            },
            "project".into(),
            &path,
        );
        state.replace_threads(Vec::new());
        assert_eq!(state.target_thread_id(), Some("new"));
        assert_eq!(state.threads[0].id, "new");
        assert_eq!(state.summary_watch_revision, 1);
        let saved: AppConfig = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        assert_eq!(saved.locked_thread_id.as_deref(), Some("new"));
    }

    #[test]
    fn successful_send_auto_mutes_only_when_enabled_and_listening() {
        use ListeningState::{Listening, Muted, Stopped};

        for (enabled, initial, expected) in [
            (true, Listening, Muted),
            (false, Listening, Listening),
            (true, Stopped, Stopped),
            (true, Muted, Muted),
        ] {
            let mut state = test_state(
                initial,
                AppConfig {
                    auto_mute_after_send: enabled,
                    trigger_unmute: "resume".to_string(),
                    ..AppConfig::default()
                },
            );

            state.record_successful_send("test", "hello", "hello");

            assert_eq!(state.state, expected);
            assert_sound_cue(&state, 1, SoundCueKind::Send);
            assert!(state.transcript_buffer.is_empty());
            assert_eq!(state.event_log, ["✓ Sent via test: hello"]);
            let expected_status = if enabled && initial == Listening {
                "Sent — auto-muted (say \"resume\" to resume)"
            } else {
                "✓ Sent via test: hello"
            };
            assert_eq!(state.status_message, expected_status);
        }
    }
}
