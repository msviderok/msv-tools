use super::*;

#[test]
fn pcm_push_meters_audio_and_emits_multiple_wav_segments() {
    let engine = VoiceEngine::new(default_trigger_config());
    let voice = vec![1_638; 3_200];
    let silence = vec![0; 11_200];

    let result = engine.push_pcm_i16(voice.clone());
    assert!((result.input_level - 0.6).abs() < 0.001);
    assert!(result.segments.is_empty());

    let result = engine.push_pcm_i16([silence.as_slice(), &voice, &silence].concat());
    assert_eq!(result.input_level, 0.0);
    assert_eq!(result.segments.len(), 2);
    for segment in result.segments {
        assert_eq!(segment.speech_epoch, 0);
        assert!(!segment.barge_in);
        assert_eq!(&segment.wav_bytes[..4], b"RIFF");
        assert_eq!(&segment.wav_bytes[8..12], b"WAVE");
        assert_eq!(&segment.wav_bytes[22..24], &1u16.to_le_bytes());
        assert_eq!(&segment.wav_bytes[24..28], &16_000u32.to_le_bytes());
        assert_eq!(&segment.wav_bytes[34..36], &16u16.to_le_bytes());
        assert_eq!(&segment.wav_bytes[44..46], &1_638i16.to_le_bytes());
    }
    assert!(engine.flush_segment().is_none());
}

#[test]
fn flush_and_reset_discard_audio_at_the_expected_boundaries() {
    let engine = VoiceEngine::new(default_trigger_config());
    engine.push_pcm_i16(vec![4_000; 320]);
    assert!(engine.flush_segment().is_none());

    engine.push_pcm_i16(vec![4_000; 3_200]);
    assert_eq!(engine.flush_segment().unwrap().wav_bytes.len(), 44 + 6_400);
    assert!(engine.flush_segment().is_none());

    engine.push_pcm_i16(vec![4_000; 3_200]);
    engine.reset_vad();
    assert!(engine.flush_segment().is_none());

    engine.push_pcm_i16(vec![4_000; 3_200]);
    engine.set_speaking(true);
    assert!(engine.flush_segment().is_none());
    assert_eq!(engine.push_pcm_i16(vec![4_000; 3_200]).input_level, 0.0);
    let segment = engine.flush_segment().unwrap();
    assert!(segment.barge_in);
    assert_eq!(segment.speech_epoch, 1);
}

#[test]
fn dictation_and_send_preserve_buffer_and_read_aloud_semantics() {
    let engine = VoiceEngine::new(default_trigger_config());
    engine.set_buffer("Please".into());
    assert_eq!(
        engine.process_transcript("um, fix login go on".into(), 0, false),
        TranscriptOutcome::new(
            TranscriptAction::Appended {
                buffer: "Please fix login go on".into(),
            },
            None,
        )
    );
    assert_eq!(
        engine.process_transcript("mate.".into(), 0, false),
        TranscriptOutcome {
            action: TranscriptAction::Send {
                text: "Please fix login".into(),
                mode: SendMode::Auto,
            },
            sound_cue: Some(SoundCueKind::Send),
            read_aloud: Some(ReadAloudMode::Default),
        },
    );
    assert!(engine.get_buffer().is_empty());
    assert_eq!(
        engine.process_transcript("use Bun, don't read, steer!".into(), 0, false),
        TranscriptOutcome {
            action: TranscriptAction::Send {
                text: "use Bun".into(),
                mode: SendMode::Steer,
            },
            sound_cue: Some(SoundCueKind::Send),
            read_aloud: Some(ReadAloudMode::Skip),
        },
    );
}

#[test]
fn read_aloud_maps_to_an_action_and_cue_without_changing_the_draft() {
    let engine = VoiceEngine::new(VoiceTriggerConfig {
        aliases_read_aloud: vec!["repeat it".into()],
        ..default_trigger_config()
    });
    engine.set_buffer("draft".into());
    for text in ["read aloud", "repeat it"] {
        assert_eq!(
            engine.process_transcript(text.into(), 0, false),
            TranscriptOutcome::new(TranscriptAction::ReadAloud, Some(SoundCueKind::ReadAloud))
        );
        assert_eq!(engine.get_buffer(), "draft");
    }
}

#[test]
fn command_processing_respects_updated_triggers_and_standby() {
    let engine = VoiceEngine::new(default_trigger_config());
    engine.update_config(VoiceTriggerConfig {
        trigger_clear: "discard draft".into(),
        silence_ms: 300,
        ..default_trigger_config()
    });

    engine.set_buffer("draft".into());
    for (text, action, cue) in [
        ("mute", TranscriptAction::Mute, Some(SoundCueKind::Mute)),
        ("discard draft", TranscriptAction::Ignored, None),
        (
            "unmute",
            TranscriptAction::Unmute,
            Some(SoundCueKind::Unmute),
        ),
    ] {
        assert_eq!(
            engine.process_transcript(text.into(), 0, false),
            TranscriptOutcome::new(action, cue)
        );
        assert_eq!(engine.get_buffer(), "draft");
    }

    for (text, action, cue) in [
        (
            "discard draft",
            TranscriptAction::Clear,
            SoundCueKind::Clear,
        ),
        (
            "stop, mate",
            TranscriptAction::StopListening,
            SoundCueKind::StopListening,
        ),
    ] {
        assert_eq!(
            engine.process_transcript(text.into(), 0, false),
            TranscriptOutcome::new(action, Some(cue))
        );
        assert!(engine.get_buffer().is_empty());
    }
    engine.set_buffer("temporary".into());
    engine.clear_buffer();
    assert!(engine.get_buffer().is_empty());

    engine.push_pcm_i16(vec![2_000; 3_200]);
    assert_eq!(engine.push_pcm_i16(vec![0; 4_800]).segments.len(), 1);
}

#[test]
fn barge_in_only_accepts_stop_commands_from_the_current_playback_epoch() {
    let engine = VoiceEngine::new(default_trigger_config());
    engine.set_buffer("draft".into());
    engine.set_speaking(true);
    engine.set_speaking(true);
    assert!(engine.is_speaking());

    let ignored = TranscriptOutcome::new(TranscriptAction::Ignored, None);
    for (text, epoch, barge_in) in [
        ("send this go on mate", 0, false),
        ("stop reading", 0, true),
        ("stop reading", 1, false),
        ("discard this go on mate", 1, true),
    ] {
        assert_eq!(
            engine.process_transcript(text.into(), epoch, barge_in),
            ignored
        );
    }

    let segment = engine
        .push_pcm_i16(vec![4_000; 48_000])
        .segments
        .pop()
        .unwrap();
    assert_eq!(
        engine.process_transcript(
            "stop reading".into(),
            segment.speech_epoch,
            segment.barge_in
        ),
        TranscriptOutcome::new(
            TranscriptAction::StopSpeaking,
            Some(SoundCueKind::StopSpeaking)
        )
    );
    assert_eq!(
        engine.process_transcript("stop reading".into(), 1, true),
        ignored
    );

    engine.set_speaking(false);
    assert!(!engine.is_speaking());
    assert_eq!(
        engine.process_transcript("stop reading".into(), 1, true),
        ignored
    );
    assert_eq!(engine.get_buffer(), "draft");
    assert_eq!(
        engine.process_transcript("again".into(), 2, false).action,
        TranscriptAction::Appended {
            buffer: "draft again".into()
        }
    );
}

#[test]
fn speech_formatter_uses_core_markdown_cleanup_and_task_status() {
    assert_eq!(
        format_spoken_summary(
            Some("**Android build**".into()),
            "**Both** ABIs passed.".into(),
            false
        ),
        "Android build is done. Both ABIs passed."
    );
    assert_eq!(
        format_spoken_summary(None, "```\ncode\n```".into(), true),
        "Task failed."
    );
}
