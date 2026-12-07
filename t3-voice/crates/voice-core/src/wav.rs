use crate::vad::TARGET_SAMPLE_RATE;
use std::io::Cursor;

/// Encode 16kHz mono f32 PCM samples into an in-memory WAV byte buffer.
pub fn encode_wav_16k(samples: &[f32]) -> hound::Result<Vec<u8>> {
    let mut cursor = Cursor::new(Vec::new());
    let spec = hound::WavSpec {
        channels: 1,
        sample_rate: TARGET_SAMPLE_RATE,
        bits_per_sample: 16,
        sample_format: hound::SampleFormat::Int,
    };
    {
        let mut writer = hound::WavWriter::new(&mut cursor, spec)?;
        for &s in samples {
            let clamped = s.clamp(-1.0, 1.0);
            writer.write_sample((clamped * i16::MAX as f32) as i16)?;
        }
        writer.finalize()?;
    }
    Ok(cursor.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_mono_16khz_signed_pcm_and_clamps_samples() {
        let bytes = encode_wav_16k(&[-2.0, -0.5, 0.0, 0.5, 2.0]).unwrap();
        let mut reader = hound::WavReader::new(Cursor::new(bytes)).unwrap();
        let spec = reader.spec();
        assert_eq!(spec.channels, 1);
        assert_eq!(spec.sample_rate, 16_000);
        assert_eq!(spec.bits_per_sample, 16);
        assert_eq!(spec.sample_format, hound::SampleFormat::Int);
        let samples: Vec<_> = reader.samples::<i16>().map(Result::unwrap).collect();
        assert_eq!(samples, [-32767, -16383, 0, 16383, 32767]);
    }
}
