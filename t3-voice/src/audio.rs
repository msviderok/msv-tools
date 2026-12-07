use anyhow::{Context, Result};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, AtomicU32, Ordering},
    mpsc::{self, Receiver},
};
use std::time::{Duration, Instant};

pub use voice_core::vad::AudioSegment;
use voice_core::vad::{SpeechEpoch, TARGET_SAMPLE_RATE, Vad};

/// List all available macOS audio input device names.
pub fn list_input_devices() -> Result<Vec<String>> {
    let devices = cpal::default_host()
        .input_devices()
        .context("Could not enumerate audio devices")?;
    Ok(devices.filter_map(|d| d.name().ok()).collect())
}

/// Get the effective input device name for `System Default (Auto)` mode.
/// Avoids Bluetooth HFP mics when a built-in/wired mic is available so Bluetooth
/// earbuds (e.g. Pixel Buds / AirPods) stay in A2DP mode with working touch controls.
pub fn auto_input_device_name() -> Option<String> {
    if coreaudio_transport::default_input_is_bluetooth()
        && let Some(non_bt) = coreaudio_transport::preferred_non_bluetooth_input_name()
    {
        return Some(non_bt);
    }
    default_input_device_name()
}

/// Get the current macOS System Default input device name.
pub fn default_input_device_name() -> Option<String> {
    cpal::default_host()
        .default_input_device()
        .and_then(|d| d.name().ok())
}

/// Handle to a running audio capture session; dropping or calling `stop()` releases the mic.
pub struct AudioCapture {
    stop_flag: Arc<AtomicBool>,
    input_level: Arc<AtomicU32>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl AudioCapture {
    pub fn stop(&self) {
        self.stop_flag.store(true, Ordering::SeqCst);
    }

    pub fn stop_and_wait(mut self) {
        self.stop();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }

    pub fn input_level(&self) -> f32 {
        if self.stop_flag.load(Ordering::SeqCst) {
            return 0.0;
        }
        f32::from_bits(self.input_level.load(Ordering::Relaxed))
    }
}

impl Drop for AudioCapture {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Start capturing audio from `preferred_device` (or macOS System Default if `None`).
/// Emits 16kHz mono speech segments tagged with the playback state during capture.
/// Automatically hot-swaps if the macOS System Default input device changes.
pub fn start_capture(
    preferred_device: Option<String>,
    silence_ms: u64,
    on_segment: impl Fn(AudioSegment) + Send + 'static,
    speech_epoch: Arc<SpeechEpoch>,
    status_cb: Arc<dyn Fn(String) + Send + Sync>,
    on_error: impl Fn(String) + Send + 'static,
) -> AudioCapture {
    let stop_flag = Arc::new(AtomicBool::new(false));
    let stop_clone = Arc::clone(&stop_flag);
    let input_level = Arc::new(AtomicU32::new(0.0_f32.to_bits()));
    let capture_level = Arc::clone(&input_level);

    let worker = std::thread::spawn(move || {
        while !stop_clone.load(Ordering::SeqCst) {
            let result = run_capture_loop(
                preferred_device.as_deref(),
                silence_ms,
                &on_segment,
                &stop_clone,
                &capture_level,
                &speech_epoch,
                &status_cb,
            );
            capture_level.store(0.0_f32.to_bits(), Ordering::Relaxed);
            if let Err(err) = result
                && !stop_clone.load(Ordering::SeqCst)
            {
                on_error(format!("{err:#}"));
                std::thread::sleep(Duration::from_millis(800));
            }
        }
    });

    AudioCapture {
        stop_flag,
        input_level,
        worker: Some(worker),
    }
}

fn pick_device(preferred: Option<&str>) -> Result<(cpal::Device, String)> {
    let host = cpal::default_host();
    if let Some(name) = preferred
        && let Ok(devices) = host.input_devices()
    {
        for dev in devices {
            if dev.name().ok().as_deref() == Some(name) {
                return Ok((dev, name.to_string()));
            }
        }
    }
    if preferred.is_none()
        && coreaudio_transport::default_input_is_bluetooth()
        && let Some(fallback_name) = coreaudio_transport::preferred_non_bluetooth_input_name()
        && let Ok(devices) = host.input_devices()
    {
        for dev in devices {
            if dev.name().ok().as_deref() == Some(fallback_name.as_str()) {
                return Ok((dev, fallback_name));
            }
        }
    }
    let dev = host
        .default_input_device()
        .context("No default audio input device found")?;
    let name = dev.name().unwrap_or_else(|_| "System Default".to_string());
    Ok((dev, name))
}

fn run_capture_loop(
    preferred: Option<&str>,
    silence_ms: u64,
    on_segment: &impl Fn(AudioSegment),
    stop_flag: &Arc<AtomicBool>,
    input_level: &AtomicU32,
    speech_epoch: &Arc<SpeechEpoch>,
    status_cb: &Arc<dyn Fn(String) + Send + Sync>,
) -> Result<()> {
    let input = open_input(preferred, speech_epoch)?;
    let active_name = &input.name;
    let pcm_ring = &input.samples;
    let error_rx = &input.errors;
    status_cb(format!(
        "Listening on {active_name} ({}Hz)",
        input.sample_rate
    ));

    let mut vad = Vad::new(silence_ms);
    let started_at = Instant::now();
    let mut last_device_check = started_at;

    while !stop_flag.load(Ordering::SeqCst) {
        if let Ok(error) = error_rx.recv_timeout(Duration::from_millis(60)) {
            if is_recoverable_stream_disconnect(&error) {
                status_cb(format!("Input {active_name} disconnected; switching device"));
                std::thread::sleep(Duration::from_millis(250));
                return Ok(());
            }
            return Err(error)
                .with_context(|| format!("Audio stream interrupted on {active_name}"));
        }

        // Hot-swap check every 1.5s when auto-following macOS System Default Input
        if preferred.is_none() && last_device_check.elapsed() >= Duration::from_millis(1500) {
            last_device_check = Instant::now();
            if let Some(current_default) = auto_input_device_name()
                && &current_default != active_name
            {
                status_cb(format!("Switched input to {current_default}"));
                return Ok(());
            }
        }

        let (epoch, chunk) = {
            let mut guard = pcm_ring.lock().unwrap();
            let epoch = speech_epoch.current();
            let samples = std::mem::take(&mut guard.samples);
            (
                epoch,
                if guard.speech_epoch == epoch {
                    samples
                } else {
                    Vec::new()
                },
            )
        };
        let segment = vad.push_f32(&chunk, started_at.elapsed(), epoch);
        input_level.store(vad.input_level().to_bits(), Ordering::Relaxed);
        if let Some(segment) = segment {
            on_segment(segment);
        }
    }

    Ok(())
}

struct InputStream {
    _stream: cpal::Stream,
    name: String,
    sample_rate: u32,
    samples: Arc<Mutex<AudioSegment>>,
    errors: Receiver<cpal::StreamError>,
}

fn is_recoverable_stream_disconnect(error: &cpal::StreamError) -> bool {
    matches!(error, cpal::StreamError::DeviceNotAvailable)
}

fn open_input(preferred: Option<&str>, speech_epoch: &Arc<SpeechEpoch>) -> Result<InputStream> {
    let (device, active_name) = pick_device(preferred)?;
    let supported_config = device
        .default_input_config()
        .context("Failed to read default input config")?;
    let sample_rate = supported_config.sample_rate().0;
    let channels = supported_config.channels() as usize;

    let pcm_ring = Arc::new(Mutex::new(AudioSegment::default()));
    let pcm_writer = Arc::clone(&pcm_ring);
    let callback_epoch = Arc::clone(speech_epoch);
    let (error_tx, error_rx) = mpsc::sync_channel(1);
    let err_fn = move |error: cpal::StreamError| {
        let _ = error_tx.try_send(error);
    };

    let stream = match supported_config.sample_format() {
        cpal::SampleFormat::F32 => device.build_input_stream(
            &supported_config.into(),
            move |data: &[f32], _| {
                push_mono_16k(data, channels, sample_rate, &pcm_writer, &callback_epoch)
            },
            err_fn,
            None,
        )?,
        cpal::SampleFormat::I16 => device.build_input_stream(
            &supported_config.into(),
            move |data: &[i16], _| {
                let f32s: Vec<f32> = data.iter().map(|&s| s as f32 / i16::MAX as f32).collect();
                push_mono_16k(&f32s, channels, sample_rate, &pcm_writer, &callback_epoch);
            },
            err_fn,
            None,
        )?,
        cpal::SampleFormat::U16 => device.build_input_stream(
            &supported_config.into(),
            move |data: &[u16], _| {
                let f32s: Vec<f32> = data
                    .iter()
                    .map(|&s| (s as f32 / u16::MAX as f32) * 2.0 - 1.0)
                    .collect();
                push_mono_16k(&f32s, channels, sample_rate, &pcm_writer, &callback_epoch);
            },
            err_fn,
            None,
        )?,
        other => anyhow::bail!("Unsupported sample format: {other:?}"),
    };

    stream.play()?;

    Ok(InputStream {
        _stream: stream,
        name: active_name,
        sample_rate,
        samples: pcm_ring,
        errors: error_rx,
    })
}

/// Capture a fixed clip directly from the microphone, without VAD or command processing.
pub fn record_clip(preferred: Option<&str>, duration: Duration) -> Result<Vec<f32>> {
    let input = open_input(preferred, &Arc::default())?;
    if let Ok(error) = input.errors.recv_timeout(duration) {
        return Err(error).context("Learning capture interrupted");
    }
    let mut samples = std::mem::take(&mut input.samples.lock().unwrap().samples);
    samples.truncate((duration.as_millis() * u128::from(TARGET_SAMPLE_RATE) / 1000) as usize);
    Ok(samples)
}

/// Mix down to mono and linear-resample to 16kHz.
fn push_mono_16k(
    interleaved: &[f32],
    channels: usize,
    in_rate: u32,
    out: &Mutex<AudioSegment>,
    speech_epoch: &SpeechEpoch,
) {
    let epoch = speech_epoch.current();
    if interleaved.is_empty() || channels == 0 {
        return;
    }
    let frames = interleaved.len() / channels;
    let mut mono = Vec::with_capacity(frames);
    for f in 0..frames {
        let mut sum = 0.0_f32;
        for c in 0..channels {
            sum += interleaved[f * channels + c];
        }
        mono.push(sum / channels as f32);
    }

    let resampled = if in_rate == TARGET_SAMPLE_RATE {
        mono
    } else {
        let ratio = in_rate as f64 / TARGET_SAMPLE_RATE as f64;
        let out_len = (mono.len() as f64 / ratio) as usize;
        let mut buf = Vec::with_capacity(out_len);
        for i in 0..out_len {
            let src_pos = i as f64 * ratio;
            let idx = src_pos as usize;
            let frac = (src_pos - idx as f64) as f32;
            let s0 = mono.get(idx).copied().unwrap_or(0.0);
            let s1 = mono.get(idx + 1).copied().unwrap_or(s0);
            buf.push(s0 + (s1 - s0) * frac);
        }
        buf
    };

    if let Ok(mut guard) = out.lock()
        && speech_epoch.current() == epoch
    {
        if guard.speech_epoch != epoch {
            guard.samples.clear();
            guard.speech_epoch = epoch;
        }
        guard.samples.extend_from_slice(&resampled);
    }
}

const TRANSPORT_BLUETOOTH: u32 = u32::from_be_bytes(*b"blue");
const TRANSPORT_BLUETOOTH_LE: u32 = u32::from_be_bytes(*b"blea");
const TRANSPORT_BUILT_IN: u32 = u32::from_be_bytes(*b"bltn");
const TRANSPORT_USB: u32 = u32::from_be_bytes(*b"usb ");

fn is_bluetooth_transport(transport: u32) -> bool {
    matches!(transport, TRANSPORT_BLUETOOTH | TRANSPORT_BLUETOOTH_LE)
}

fn select_non_bluetooth_candidate(candidates: &[(String, u32)]) -> Option<String> {
    candidates
        .iter()
        .find(|(_, t)| *t == TRANSPORT_BUILT_IN)
        .or_else(|| candidates.iter().find(|(_, t)| *t == TRANSPORT_USB))
        .or_else(|| candidates.iter().find(|(_, t)| !is_bluetooth_transport(*t)))
        .map(|(name, _)| name.clone())
}

#[cfg(target_os = "macos")]
mod coreaudio_transport {
    use super::{is_bluetooth_transport, select_non_bluetooth_candidate};
    use std::ffi::{CStr, c_char, c_void};
    use std::ptr;

    type AudioObjectID = u32;
    type OSStatus = i32;
    type CFStringRef = *const c_void;

    const AUDIO_OBJECT_SYSTEM: AudioObjectID = 1;
    const SCOPE_GLOBAL: u32 = u32::from_be_bytes(*b"glob");
    const SCOPE_INPUT: u32 = u32::from_be_bytes(*b"inpt");
    const ELEMENT_MAIN: u32 = 0;

    const PROP_DEVICES: u32 = u32::from_be_bytes(*b"dev#");
    const PROP_DEFAULT_INPUT_DEVICE: u32 = u32::from_be_bytes(*b"dIn ");
    const PROP_TRANSPORT_TYPE: u32 = u32::from_be_bytes(*b"tran");
    const PROP_DEVICE_NAME: u32 = u32::from_be_bytes(*b"lnam");
    const PROP_STREAM_CONFIGURATION: u32 = u32::from_be_bytes(*b"slay");

    const CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;

    #[repr(C)]
    struct AudioObjectPropertyAddress {
        selector: u32,
        scope: u32,
        element: u32,
    }

    #[repr(C)]
    struct AudioBuffer {
        number_channels: u32,
        data_byte_size: u32,
        data: *mut c_void,
    }

    #[repr(C)]
    struct AudioBufferListHeader {
        number_buffers: u32,
    }

    #[link(name = "CoreAudio", kind = "framework")]
    unsafe extern "C" {
        fn AudioObjectGetPropertyDataSize(
            object_id: AudioObjectID,
            address: *const AudioObjectPropertyAddress,
            qualifier_data_size: u32,
            qualifier_data: *const c_void,
            out_data_size: *mut u32,
        ) -> OSStatus;

        fn AudioObjectGetPropertyData(
            object_id: AudioObjectID,
            address: *const AudioObjectPropertyAddress,
            qualifier_data_size: u32,
            qualifier_data: *const c_void,
            io_data_size: *mut u32,
            out_data: *mut c_void,
        ) -> OSStatus;
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFStringGetCString(
            the_string: CFStringRef,
            buffer: *mut c_char,
            buffer_size: isize,
            encoding: u32,
        ) -> u8;
        fn CFRelease(cf: *const c_void);
    }

    fn device_transport_type(device_id: AudioObjectID) -> Option<u32> {
        let addr = AudioObjectPropertyAddress {
            selector: PROP_TRANSPORT_TYPE,
            scope: SCOPE_GLOBAL,
            element: ELEMENT_MAIN,
        };
        let mut transport: u32 = 0;
        let mut size = std::mem::size_of::<u32>() as u32;
        let status = unsafe {
            AudioObjectGetPropertyData(
                device_id,
                &addr,
                0,
                ptr::null(),
                &mut size,
                (&mut transport as *mut u32).cast(),
            )
        };
        (status == 0).then_some(transport)
    }

    fn has_input_channels(device_id: AudioObjectID) -> bool {
        let addr = AudioObjectPropertyAddress {
            selector: PROP_STREAM_CONFIGURATION,
            scope: SCOPE_INPUT,
            element: ELEMENT_MAIN,
        };
        let mut size: u32 = 0;
        let status =
            unsafe { AudioObjectGetPropertyDataSize(device_id, &addr, 0, ptr::null(), &mut size) };
        if status != 0 || (size as usize) < std::mem::size_of::<AudioBufferListHeader>() {
            return false;
        }
        let mut raw = vec![0_u64; (size as usize).div_ceil(8)];
        let status = unsafe {
            AudioObjectGetPropertyData(
                device_id,
                &addr,
                0,
                ptr::null(),
                &mut size,
                raw.as_mut_ptr().cast(),
            )
        };
        if status != 0 {
            return false;
        }
        let num_buffers =
            unsafe { (*(raw.as_ptr().cast::<AudioBufferListHeader>())).number_buffers };
        let header_size = std::mem::size_of::<AudioBufferListHeader>();
        let buf_align = std::mem::align_of::<AudioBuffer>();
        let buffers_offset = header_size.div_ceil(buf_align) * buf_align;
        let base_ptr = raw.as_ptr().cast::<u8>();
        for i in 0..(num_buffers as usize) {
            let offset = buffers_offset + i * std::mem::size_of::<AudioBuffer>();
            if offset + std::mem::size_of::<AudioBuffer>() > size as usize {
                break;
            }
            let buf = unsafe { &*(base_ptr.add(offset).cast::<AudioBuffer>()) };
            if buf.number_channels > 0 {
                return true;
            }
        }
        false
    }

    fn device_name(device_id: AudioObjectID) -> Option<String> {
        let addr = AudioObjectPropertyAddress {
            selector: PROP_DEVICE_NAME,
            scope: SCOPE_GLOBAL,
            element: ELEMENT_MAIN,
        };
        let mut cf_name: CFStringRef = ptr::null();
        let mut size = std::mem::size_of::<CFStringRef>() as u32;
        let status = unsafe {
            AudioObjectGetPropertyData(
                device_id,
                &addr,
                0,
                ptr::null(),
                &mut size,
                (&mut cf_name as *mut CFStringRef).cast(),
            )
        };
        if status != 0 || cf_name.is_null() {
            return None;
        }
        let mut buf = [0_i8; 256];
        let ok = unsafe {
            CFStringGetCString(
                cf_name,
                buf.as_mut_ptr(),
                buf.len() as isize,
                CF_STRING_ENCODING_UTF8,
            ) != 0
        };
        unsafe { CFRelease(cf_name) };
        if !ok {
            return None;
        }
        let cstr = unsafe { CStr::from_ptr(buf.as_ptr()) };
        cstr.to_str().ok().map(str::to_owned)
    }

    pub fn default_input_is_bluetooth() -> bool {
        let addr = AudioObjectPropertyAddress {
            selector: PROP_DEFAULT_INPUT_DEVICE,
            scope: SCOPE_GLOBAL,
            element: ELEMENT_MAIN,
        };
        let mut device_id: AudioObjectID = 0;
        let mut size = std::mem::size_of::<AudioObjectID>() as u32;
        let status = unsafe {
            AudioObjectGetPropertyData(
                AUDIO_OBJECT_SYSTEM,
                &addr,
                0,
                ptr::null(),
                &mut size,
                (&mut device_id as *mut AudioObjectID).cast(),
            )
        };
        if status != 0 || device_id == 0 {
            return false;
        }
        device_transport_type(device_id).is_some_and(is_bluetooth_transport)
    }

    pub fn preferred_non_bluetooth_input_name() -> Option<String> {
        let addr = AudioObjectPropertyAddress {
            selector: PROP_DEVICES,
            scope: SCOPE_GLOBAL,
            element: ELEMENT_MAIN,
        };
        let mut size: u32 = 0;
        let status = unsafe {
            AudioObjectGetPropertyDataSize(AUDIO_OBJECT_SYSTEM, &addr, 0, ptr::null(), &mut size)
        };
        if status != 0 || size == 0 {
            return None;
        }
        let count = (size as usize) / std::mem::size_of::<AudioObjectID>();
        let mut devices = vec![0_u32; count];
        let status = unsafe {
            AudioObjectGetPropertyData(
                AUDIO_OBJECT_SYSTEM,
                &addr,
                0,
                ptr::null(),
                &mut size,
                devices.as_mut_ptr().cast(),
            )
        };
        if status != 0 {
            return None;
        }
        let candidates: Vec<(String, u32)> = devices
            .into_iter()
            .filter(|&id| has_input_channels(id))
            .filter_map(|id| Some((device_name(id)?, device_transport_type(id)?)))
            .collect();
        select_non_bluetooth_candidate(&candidates)
    }
}

#[cfg(not(target_os = "macos"))]
mod coreaudio_transport {
    pub fn default_input_is_bluetooth() -> bool {
        false
    }

    pub fn preferred_non_bluetooth_input_name() -> Option<String> {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn skips_bluetooth_and_prefers_built_in_or_usb() {
        let devices = vec![
            (
                "Myroslav's Pixel Buds Pro 2".to_string(),
                TRANSPORT_BLUETOOTH,
            ),
            ("MacBook Pro Microphone".to_string(), TRANSPORT_BUILT_IN),
            ("USB Desk Mic".to_string(), TRANSPORT_USB),
        ];
        assert_eq!(
            select_non_bluetooth_candidate(&devices).as_deref(),
            Some("MacBook Pro Microphone")
        );

        let usb_only = vec![
            ("Pixel Buds".to_string(), TRANSPORT_BLUETOOTH_LE),
            ("USB Desk Mic".to_string(), TRANSPORT_USB),
        ];
        assert_eq!(
            select_non_bluetooth_candidate(&usb_only).as_deref(),
            Some("USB Desk Mic")
        );

        let bt_only = vec![("Pixel Buds".to_string(), TRANSPORT_BLUETOOTH)];
        assert_eq!(select_non_bluetooth_candidate(&bt_only), None);
    }

    #[test]
    fn treats_device_not_available_as_recoverable_disconnect() {
        assert!(is_recoverable_stream_disconnect(
            &cpal::StreamError::DeviceNotAvailable
        ));
        assert!(!is_recoverable_stream_disconnect(
            &cpal::StreamError::BackendSpecific {
                err: cpal::BackendSpecificError {
                    description: "backend failure".to_string(),
                },
            }
        ));
    }
}
