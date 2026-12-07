use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

pub const TARGET_SAMPLE_RATE: u32 = 16_000;
const PRE_ROLL_SAMPLES: usize = TARGET_SAMPLE_RATE as usize * 350 / 1000;
const MIN_SEGMENT_SAMPLES: usize = TARGET_SAMPLE_RATE as usize / 5;
const MAX_SEGMENT_SAMPLES: usize = TARGET_SAMPLE_RATE as usize * 20;
const MAX_BARGE_IN_SAMPLES: usize = TARGET_SAMPLE_RATE as usize * 3;
const VAD_THRESHOLD: f32 = 0.010;

#[derive(Debug, Default)]
pub struct AudioSegment {
    pub samples: Vec<f32>,
    pub speech_epoch: u64,
}

pub const fn is_speech_suppressed(speech_epoch: u64) -> bool {
    speech_epoch % 2 == 1
}

/// Changes the epoch on playback transitions so callers can discard stale capture and STT results.
#[derive(Default)]
pub struct SpeechEpoch(AtomicU64);

impl SpeechEpoch {
    pub fn current(&self) -> u64 {
        self.0.load(Ordering::Acquire)
    }

    pub fn set_suppressed(&self, suppressed: bool) {
        let mut epoch = self.current();
        while is_speech_suppressed(epoch) != suppressed {
            match self.0.compare_exchange_weak(
                epoch,
                epoch.wrapping_add(1),
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => break,
                Err(current) => epoch = current,
            }
        }
    }
}

pub struct Vad {
    epoch: u64,
    silence: Duration,
    pre_roll: Vec<f32>,
    speech: Vec<f32>,
    last_voice_at: Option<Duration>,
    input_level: f32,
}

impl Vad {
    pub fn new(silence_ms: u64) -> Self {
        Self {
            epoch: 0,
            silence: Duration::from_millis(silence_ms.max(300)),
            pre_roll: Vec::with_capacity(PRE_ROLL_SAMPLES * 2),
            speech: Vec::new(),
            last_voice_at: None,
            input_level: 0.0,
        }
    }

    pub fn input_level(&self) -> f32 {
        self.input_level
    }

    pub fn set_silence_ms(&mut self, silence_ms: u64) {
        self.silence = Duration::from_millis(silence_ms.max(300));
    }

    /// Finish the current utterance, discarding pre-roll and undersized audio.
    pub fn flush(&mut self) -> Option<AudioSegment> {
        self.pre_roll.clear();
        self.input_level = 0.0;
        self.take_speech()
    }

    fn take_speech(&mut self) -> Option<AudioSegment> {
        self.last_voice_at = None;
        if self.speech.len() < MIN_SEGMENT_SAMPLES {
            self.speech.clear();
            return None;
        }
        Some(AudioSegment {
            samples: std::mem::take(&mut self.speech),
            speech_epoch: self.epoch,
        })
    }

    /// Feed mono 16 kHz PCM using elapsed time from a stable, monotonic capture clock.
    /// An empty chunk synchronizes the epoch and clears the meter without extending speech.
    pub fn push_f32(
        &mut self,
        chunk: &[f32],
        elapsed: Duration,
        epoch: u64,
    ) -> Option<AudioSegment> {
        if self.epoch != epoch {
            self.epoch = epoch;
            self.pre_roll.clear();
            self.speech.clear();
            self.last_voice_at = None;
        }
        self.input_level = 0.0;
        if chunk.is_empty() {
            return None;
        }

        let rms = (chunk.iter().map(|s| s * s).sum::<f32>() / chunk.len() as f32).sqrt();
        let suppressed = is_speech_suppressed(epoch);
        if !suppressed && rms.is_finite() {
            self.input_level = (rms * 12.0).clamp(0.0, 1.0);
        }
        if rms >= VAD_THRESHOLD {
            if self.last_voice_at.is_none() {
                self.speech.append(&mut self.pre_roll);
            }
            self.last_voice_at = Some(elapsed);
            self.speech.extend_from_slice(chunk);
        } else if self.last_voice_at.is_some() {
            self.speech.extend_from_slice(chunk);
        } else {
            self.pre_roll.extend_from_slice(chunk);
            let excess = self.pre_roll.len().saturating_sub(PRE_ROLL_SAMPLES);
            self.pre_roll.drain(..excess);
        }

        let max_samples = if suppressed {
            MAX_BARGE_IN_SAMPLES
        } else {
            MAX_SEGMENT_SAMPLES
        };
        let last_voice_at = self.last_voice_at?;
        if elapsed.saturating_sub(last_voice_at) < self.silence && self.speech.len() < max_samples {
            return None;
        }

        self.take_speech()
    }

    /// Feed signed 16-bit PCM with the same segmentation and metering as float PCM.
    pub fn push_i16(
        &mut self,
        chunk: &[i16],
        elapsed: Duration,
        epoch: u64,
    ) -> Option<AudioSegment> {
        let samples: Vec<_> = chunk.iter().map(|&s| s as f32 / i16::MAX as f32).collect();
        self.push_f32(&samples, elapsed, epoch)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retains_bounded_pre_roll_and_emits_after_configured_silence() {
        let mut vad = Vad::new(700);
        let quiet = vec![0.0; 960];
        for tick in 0..10 {
            assert!(
                vad.push_f32(&quiet, Duration::from_millis(tick * 60), 0)
                    .is_none()
            );
        }
        let voice = vec![0.05; 960];
        assert!(
            vad.push_f32(&voice, Duration::from_millis(600), 0)
                .is_none()
        );
        assert!((vad.input_level() - 0.6).abs() < 0.001);
        assert!(
            vad.push_f32(&quiet, Duration::from_millis(1299), 0)
                .is_none()
        );
        let segment = vad
            .push_f32(&quiet, Duration::from_millis(1300), 0)
            .unwrap();
        assert_eq!(segment.samples.len(), PRE_ROLL_SAMPLES + 3 * 960);
        assert!(
            segment.samples[..PRE_ROLL_SAMPLES]
                .iter()
                .all(|&s| s == 0.0)
        );
        assert_eq!(
            &segment.samples[PRE_ROLL_SAMPLES..PRE_ROLL_SAMPLES + 960],
            &voice
        );
        assert_eq!(segment.speech_epoch, 0);
        assert_eq!(vad.input_level(), 0.0);
    }

    #[test]
    fn ignores_short_segments_and_applies_silence_floor() {
        let mut vad = Vad::new(10);
        let quiet = [0.0; 100];
        vad.push_f32(&[0.1; 100], Duration::ZERO, 0);
        vad.push_f32(&quiet, Duration::from_millis(299), 0);
        assert!(vad.last_voice_at.is_some());
        assert!(
            vad.push_f32(&quiet, Duration::from_millis(300), 0)
                .is_none()
        );
        assert!(vad.last_voice_at.is_none());
    }

    #[test]
    fn transitions_discard_earlier_audio_and_suppressed_chunks_are_tagged_and_metered_silent() {
        let epoch = SpeechEpoch::default();
        let mut vad = Vad::new(700);
        vad.push_f32(&[0.05; 960], Duration::ZERO, epoch.current());
        epoch.set_suppressed(true);
        epoch.set_suppressed(true);
        assert_eq!(epoch.current(), 1);
        assert!(
            vad.push_i16(&[], Duration::from_millis(60), epoch.current())
                .is_none()
        );
        let barge_in = vec![5000i16; MAX_BARGE_IN_SAMPLES];
        let segment = vad
            .push_i16(&barge_in, Duration::from_secs(3), epoch.current())
            .unwrap();
        assert_eq!(segment.samples.len(), MAX_BARGE_IN_SAMPLES);
        assert_eq!(segment.samples[0], 5000.0 / i16::MAX as f32);
        assert!(is_speech_suppressed(segment.speech_epoch));
        assert_eq!(vad.input_level(), 0.0);

        vad.push_i16(&[5000; 960], Duration::from_millis(3060), epoch.current());
        epoch.set_suppressed(false);
        assert_eq!(epoch.current(), 2);
        let normal = vec![0.1; MAX_SEGMENT_SAMPLES];
        let segment = vad
            .push_f32(&normal, Duration::from_secs(23), epoch.current())
            .unwrap();
        assert_eq!(segment.samples, normal);
        assert!(!is_speech_suppressed(segment.speech_epoch));
        assert_eq!(vad.input_level(), 1.0);
    }
}
