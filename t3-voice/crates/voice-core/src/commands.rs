use std::collections::HashSet;

use crate::protocol::VoiceSettings;

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TriggerCommand {
    Send,
    Steer,
    Clear,
    Mute,
    Unmute,
    Stop,
    ReadAloud,
}

impl TriggerCommand {
    const ALL: [Self; 7] = [
        Self::Stop,
        Self::Mute,
        Self::Clear,
        Self::Send,
        Self::Steer,
        Self::Unmute,
        Self::ReadAloud,
    ];

    fn phrases(self, cfg: &VoiceSettings) -> impl Iterator<Item = &str> {
        let (primary, aliases) = match self {
            Self::Send => (&cfg.trigger_send, &cfg.aliases_send),
            Self::Steer => (&cfg.trigger_steer, &cfg.aliases_steer),
            Self::Clear => (&cfg.trigger_clear, &cfg.aliases_clear),
            Self::Mute => (&cfg.trigger_mute, &cfg.aliases_mute),
            Self::Unmute => (&cfg.trigger_unmute, &cfg.aliases_unmute),
            Self::Stop => (&cfg.trigger_stop, &cfg.aliases_stop),
            Self::ReadAloud => (&cfg.trigger_read_aloud, &cfg.aliases_read_aloud),
        };
        std::iter::once(primary.as_str()).chain(aliases.iter().map(String::as_str))
    }
}

impl VoiceSettings {
    pub fn prompt_hint(&self) -> String {
        let mut seen = HashSet::new();
        let mut phrases = TriggerCommand::ALL
            .into_iter()
            .flat_map(|command| command.phrases(self))
            .map(clean_learned_phrase)
            .filter(|phrase| !phrase.is_empty() && seen.insert(normalize_words(phrase)))
            .collect::<Vec<_>>()
            .join(". ");
        if !phrases.is_empty() {
            phrases.push('.');
        }
        phrases
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReadAloudMode {
    Default,
    Skip,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VoiceAction {
    /// Append cleaned text to the live buffer.
    Append(String),
    /// Send the full buffer (plus any text before the trigger) in `auto` mode.
    SendAuto {
        prompt: String,
        read_aloud: ReadAloudMode,
    },
    /// Send the full buffer (plus any text before the trigger) in `steer` mode.
    SendSteer {
        prompt: String,
        read_aloud: ReadAloudMode,
    },
    /// Clear the current buffer.
    Clear,
    /// Enter Muted (Standby) mode.
    Mute,
    /// Exit Muted (Standby) mode and resume buffering.
    Unmute,
    /// Stop listening completely and release the microphone.
    Stop,
    /// Speak the latest reply without changing the draft.
    ReadAloud,
    /// Nothing actionable (blank/noise or ignored while muted).
    NoOp,
}

/// Strip Whisper noise/hallucination tags (`[BLANK_AUDIO]`, `(music)`, `*click*`),
/// ellipses (`...`, `…`), standalone filler sounds (`uh`, `um`, `erm`, `hmm`, etc.),
/// and stray leading punctuation.
pub fn clean_transcript(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut chars = raw.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '[' {
            for inner in chars.by_ref() {
                if inner == ']' {
                    break;
                }
            }
            out.push(' ');
        } else if c == '(' {
            for inner in chars.by_ref() {
                if inner == ')' {
                    break;
                }
            }
            out.push(' ');
        } else if c == '*' {
            for inner in chars.by_ref() {
                if inner == '*' {
                    break;
                }
            }
            out.push(' ');
        } else if c == '…' || c == '♪' {
            out.push(' ');
        } else {
            out.push(c);
        }
    }

    // Replace `...` / `..` with a space
    let no_ellipses = out.replace("...", " ").replace("..", " ");

    // Drop standalone filler words/sounds (e.g. "uh", "um,", "hmm.", "uhh...")
    const FILLERS: &[&str] = &[
        "uh", "uhh", "uhhh", "um", "umm", "ummm", "er", "erm", "hmm", "hmmm", "mm", "mmm", "ah",
        "ahh",
    ];

    let kept: Vec<&str> = no_ellipses
        .split_whitespace()
        .filter(|tok| {
            let core: String = tok
                .chars()
                .filter(|c| c.is_alphanumeric())
                .map(|c| c.to_ascii_lowercase())
                .collect();
            !core.is_empty() && !FILLERS.contains(&core.as_str())
        })
        .collect();

    let joined = kept.join(" ");
    joined
        .trim_start_matches(|c: char| {
            matches!(c, ',' | '.' | ';' | ':' | '-' | '–' | '—' | '!' | '?') || c.is_whitespace()
        })
        .trim()
        .to_string()
}

/// Normalize text for fuzzy suffix matching: lowercase alphanumeric words only.
fn normalize_words(s: &str) -> Vec<String> {
    s.split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(|w| w.to_lowercase())
        .collect()
}

pub fn clean_learned_phrase(heard: &str) -> String {
    clean_transcript(heard)
        .trim_matches(|c: char| !c.is_alphanumeric())
        .to_owned()
}

pub fn add_alias(list: &mut Vec<String>, heard: &str) -> bool {
    const MAX_ALIASES: usize = 20;

    let phrase = clean_learned_phrase(heard);
    let words = normalize_words(&phrase);
    if words.is_empty()
        || list.len() >= MAX_ALIASES
        || list.iter().any(|alias| normalize_words(alias) == words)
    {
        return false;
    }
    list.push(phrase);
    true
}

struct MatchText<'a> {
    text: &'a str,
    words: Vec<(usize, String)>,
}

impl<'a> MatchText<'a> {
    fn new(text: &'a str) -> Self {
        let mut words = Vec::new();
        let mut start = None;
        for (index, ch) in text.char_indices().chain([(text.len(), ' ')]) {
            if ch.is_alphanumeric() {
                start.get_or_insert(index);
            } else if let Some(offset) = start.take() {
                words.push((offset, text[offset..index].to_lowercase()));
            }
        }
        Self { text, words }
    }

    fn strip_suffix(&self, target: &[String]) -> Option<&'a str> {
        if target.is_empty() {
            return None;
        }
        let offset = self.words.len().checked_sub(target.len())?;
        if !self.words[offset..].iter().map(|(_, word)| word).eq(target) {
            return None;
        }
        let cut_at = self.words[offset].0;
        Some(self.text[..cut_at].trim_end_matches(|c: char| {
            c.is_whitespace() || matches!(c, ',' | ';' | '-' | '–' | '—' | ':')
        }))
    }

    fn longest_suffix(&self, phrases: impl IntoIterator<Item = &'a str>) -> Option<&'a str> {
        phrases
            .into_iter()
            .filter_map(|phrase| self.strip_suffix(&normalize_words(phrase)))
            .min_by_key(|prefix| prefix.len())
    }
}

/// Evaluate a newly transcribed chunk against the current buffer.
pub fn process_chunk(
    raw_chunk: &str,
    existing_buffer: &str,
    is_muted: bool,
    cfg: &VoiceSettings,
) -> VoiceAction {
    let cleaned = clean_transcript(raw_chunk);
    if cleaned.is_empty() {
        return VoiceAction::NoOp;
    }
    let chunk = MatchText::new(&cleaned);

    if is_muted {
        let phrases = TriggerCommand::Unmute
            .phrases(cfg)
            .chain(["un mute", "on mute", "and mute"]);
        return if chunk.longest_suffix(phrases).is_some() {
            VoiceAction::Unmute
        } else {
            VoiceAction::NoOp
        };
    }

    // Send and steer may be split across VAD chunks.
    let combined = join_non_empty(existing_buffer, &cleaned);
    let combined = MatchText::new(&combined);
    let mut best = None;
    let mut best_words = 0;
    for command in TriggerCommand::ALL {
        let text = match command {
            TriggerCommand::Stop
            | TriggerCommand::Mute
            | TriggerCommand::Clear
            | TriggerCommand::ReadAloud => &chunk,
            TriggerCommand::Send | TriggerCommand::Steer => &combined,
            TriggerCommand::Unmute => continue,
        };
        let consider = |phrase: &str| {
            let words = normalize_words(phrase);
            // Equal-length matches at the same suffix are equivalent. Keep command priority for ties.
            if words.len() > best_words
                && let Some(prefix) = text.strip_suffix(&words)
            {
                if command == TriggerCommand::ReadAloud
                    && (!existing_buffer.trim().is_empty() || !prefix.is_empty())
                {
                    return;
                }
                best = Some((command, prefix));
                best_words = words.len();
            }
        };
        command.phrases(cfg).for_each(consider);
    }

    match best {
        Some((TriggerCommand::Stop, _)) => VoiceAction::Stop,
        Some((TriggerCommand::Mute, _)) => VoiceAction::Mute,
        Some((TriggerCommand::Clear, _)) => VoiceAction::Clear,
        Some((TriggerCommand::ReadAloud, _)) => VoiceAction::ReadAloud,
        Some((command @ (TriggerCommand::Send | TriggerCommand::Steer), prefix)) => {
            let prefix = MatchText::new(prefix);
            let opt_out = prefix.longest_suffix([
                "don't read",
                "dont read",
                "do not read",
                "no reading",
                "no read",
                "skip reading",
                "skip read",
            ]);
            let (prompt, read_aloud) = if let Some(prompt) = opt_out {
                (prompt, ReadAloudMode::Skip)
            } else {
                (prefix.text, ReadAloudMode::Default)
            };
            if prompt.is_empty() {
                VoiceAction::NoOp
            } else if command == TriggerCommand::Steer {
                VoiceAction::SendSteer {
                    prompt: prompt.to_owned(),
                    read_aloud,
                }
            } else {
                VoiceAction::SendAuto {
                    prompt: prompt.to_owned(),
                    read_aloud,
                }
            }
        }
        _ => VoiceAction::Append(cleaned),
    }
}

pub fn is_stop_speaking_command(raw: &str) -> bool {
    let cleaned = clean_transcript(raw);
    MatchText::new(&cleaned)
        .longest_suffix([
            "stop",
            "stop reading",
            "stop mate",
            "okay okay",
            "ok ok",
            "kk",
            "k k",
            "kay kay",
        ])
        .is_some()
}

fn join_non_empty(a: &str, b: &str) -> String {
    match (a.trim(), b.trim()) {
        ("", "") => String::new(),
        ("", y) => y.to_string(),
        (x, "") => x.to_string(),
        (x, y) => format!("{x} {y}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg() -> VoiceSettings {
        VoiceSettings::default()
    }

    #[test]
    fn cleans_whisper_noise_tags() {
        assert_eq!(
            clean_transcript("  [BLANK_AUDIO] , . uh... um, hello... world (music) *click* hmm."),
            "hello world"
        );
    }

    #[test]
    fn learned_send_alias_strips_the_longest_suffix_across_commands_and_chunks() {
        let mut config = cfg();
        assert!(add_alias(&mut config.aliases_send, "grow old, mate"));
        assert!(add_alias(&mut config.aliases_stop, "old mate"));
        for (chunk, buffer) in [
            ("Check the diff, GROW OLD, MATE!", ""),
            ("old, mate.", "Check the diff, grow"),
        ] {
            assert_eq!(
                process_chunk(chunk, buffer, false, &config),
                VoiceAction::SendAuto {
                    prompt: "Check the diff".into(),
                    read_aloud: ReadAloudMode::Default,
                }
            );
        }
        assert!(config.prompt_hint().contains("grow old, mate."));
        assert!(config.prompt_hint().contains("go on, mate."));
    }

    #[test]
    fn learned_aliases_support_unmute_in_standby() {
        let config = VoiceSettings {
            aliases_unmute: vec!["wake up".into()],
            ..cfg()
        };
        assert_eq!(
            process_chunk("wake up.", "Keep this", true, &config),
            VoiceAction::Unmute
        );
    }

    #[test]
    fn read_aloud_uses_the_primary_or_learned_phrase_while_listening() {
        let mut config = cfg();
        assert!(add_alias(&mut config.aliases_read_aloud, "repeat, mate"));
        assert!(add_alias(&mut config.aliases_stop, "mate"));
        for phrase in ["READ ALOUD!", "Repeat, mate."] {
            assert_eq!(
                process_chunk(phrase, "", false, &config),
                VoiceAction::ReadAloud
            );
            assert_eq!(process_chunk(phrase, "", true, &config), VoiceAction::NoOp);
        }
        assert_eq!(
            process_chunk("READ ALOUD!", "Keep this draft", false, &config),
            VoiceAction::Append("READ ALOUD!".into())
        );
        assert_eq!(
            process_chunk("do not trigger read aloud", "", false, &config),
            VoiceAction::Append("do not trigger read aloud".into())
        );
        assert_eq!(
            process_chunk("aloud", "read", false, &config),
            VoiceAction::Append("aloud".into())
        );
        assert!(config.prompt_hint().contains("read aloud."));
        assert!(config.prompt_hint().contains("repeat, mate."));
    }

    #[test]
    fn add_alias_cleans_noise_deduplicates_and_limits_each_list() {
        let mut aliases = Vec::new();
        assert!(add_alias(
            &mut aliases,
            " [BLANK_AUDIO] — Grow old, mate?! (music)"
        ));
        assert_eq!(aliases, ["Grow old, mate"]);
        assert!(!add_alias(&mut aliases, "grow OLD mate."));
        assert!(!add_alias(&mut aliases, "[BLANK_AUDIO] *click* um..."));
        for i in 1..20 {
            assert!(add_alias(&mut aliases, &format!("variation {i}")));
        }
        assert!(!add_alias(&mut aliases, "new variation"));
        assert_eq!(aliases.len(), 20);
    }

    #[test]
    fn deserializes_existing_voice_settings_without_alias_fields() {
        let settings: VoiceSettings = serde_json::from_str(
            r#"{"triggerSend":"send","triggerSteer":"steer","triggerElaborate":"elaborate",
                "triggerClear":"clear","triggerMute":"mute","triggerUnmute":"unmute",
                "triggerStop":"stop","silenceMs":740}"#,
        )
        .unwrap();
        for command in TriggerCommand::ALL {
            assert_eq!(command.phrases(&settings).count(), 1);
        }
        assert_eq!(settings.trigger_send, "send");
        assert_eq!(settings.trigger_read_aloud, "read aloud");
        assert!(settings.aliases_read_aloud.is_empty());
        assert_eq!(settings.silence_ms, 740);
        let patch: crate::protocol::VoiceSettingsPatch =
            serde_json::from_str(r#"{"triggerSend":"go"}"#).unwrap();
        assert!(patch.aliases_send.is_none());
        assert!(patch.trigger_read_aloud.is_none());
        assert!(patch.aliases_read_aloud.is_none());
    }

    #[test]
    fn triggers_send_auto_and_strips_phrase() {
        let action = process_chunk("fix the login bug, go on mate.", "Please", false, &cfg());
        assert_eq!(
            action,
            VoiceAction::SendAuto {
                prompt: "Please fix the login bug".into(),
                read_aloud: ReadAloudMode::Default
            }
        );
    }

    #[test]
    fn triggers_steer_and_strips_phrase() {
        let action = process_chunk("use bun instead steer!", "", false, &cfg());
        assert_eq!(
            action,
            VoiceAction::SendSteer {
                prompt: "use bun instead".into(),
                read_aloud: ReadAloudMode::Default
            }
        );
    }

    #[test]
    fn detects_only_trailing_stop_speaking_phrases() {
        for phrase in [
            "stop",
            "Stop.",
            "stop reading",
            "stop mate",
            "okay okay",
            "ok, ok!",
            "kk",
            "K K",
            "kay kay",
            "please, stop reading!",
            "[noise] stop",
        ] {
            assert!(is_stop_speaking_command(phrase), "{phrase}");
        }
        for phrase in [
            "the bus stopped here",
            "stop by the store",
            "okay okay, moving on",
            "bookkeeping",
            "unmute",
            "go on mate",
            "",
        ] {
            assert!(!is_stop_speaking_command(phrase), "{phrase}");
        }
    }

    #[test]
    fn strips_trailing_read_aloud_opt_out_before_either_send_trigger() {
        for phrase in [
            "DON’T read!",
            "dont read",
            "do not read",
            "no reading",
            "no, read",
            "skip reading",
            "skip read",
        ] {
            assert_eq!(
                process_chunk(
                    &format!("{phrase}, go on, mate!"),
                    "Fix this,",
                    false,
                    &cfg()
                ),
                VoiceAction::SendAuto {
                    prompt: "Fix this".into(),
                    read_aloud: ReadAloudMode::Skip
                }
            );
            assert_eq!(
                process_chunk("steer!", &format!("Fix this, {phrase}"), false, &cfg()),
                VoiceAction::SendSteer {
                    prompt: "Fix this".into(),
                    read_aloud: ReadAloudMode::Skip
                }
            );
        }
        assert_eq!(
            process_chunk("Don't read from disk, go on mate", "", false, &cfg()),
            VoiceAction::SendAuto {
                prompt: "Don't read from disk".into(),
                read_aloud: ReadAloudMode::Default
            }
        );
        assert_eq!(
            process_chunk("no read, steer", "", false, &cfg()),
            VoiceAction::NoOp
        );
    }

    #[test]
    fn triggers_clear_on_scratch_that() {
        let action = process_chunk("actually scratch that.", "old stuff", false, &cfg());
        assert_eq!(action, VoiceAction::Clear);
    }

    #[test]
    fn mute_ignores_normal_speech_until_unmute() {
        assert_eq!(
            process_chunk("mute", "buf", false, &cfg()),
            VoiceAction::Mute
        );
        assert_eq!(
            process_chunk("talking to coworker go on mate", "buf", true, &cfg()),
            VoiceAction::NoOp
        );
        assert_eq!(
            process_chunk("unmute.", "buf", true, &cfg()),
            VoiceAction::Unmute
        );
    }

    #[test]
    fn triggers_stop_only_when_listening_not_muted() {
        assert_eq!(
            process_chunk("stop, mate.", "buf", false, &cfg()),
            VoiceAction::Stop
        );
        assert_eq!(
            process_chunk("stop mate", "buf", true, &cfg()),
            VoiceAction::NoOp
        );
    }
}
