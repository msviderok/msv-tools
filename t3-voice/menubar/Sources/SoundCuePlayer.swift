import AVFoundation
import Observation

@Observable
@MainActor
final class SoundCuePlayer: NSObject, AVAudioPlayerDelegate {
    private static let preferenceKey = "T3VoiceSoundCuesEnabled"
    private static let sampleRate = 44_100

    var enabled = UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.preferenceKey) }
    }

    private struct Note {
        let frequency: Double
        let onset: Double
        let duration: Double
        let gain: Double

        init(_ frequency: Double, at onset: Double, for duration: Double, gain: Double = 1) {
            self.frequency = frequency
            self.onset = onset
            self.duration = duration
            self.gain = gain
        }
    }

    private let chimes: [SoundCueKind: Data]
    @ObservationIgnored private var players: [AVAudioPlayer] = []

    override init() {
        let a4 = 440.0, c5 = 523.25, d5 = 587.33, e5 = 659.25
        let f5 = 698.46, g5 = 783.99, a5 = 880.0
        let notes: [SoundCueKind: [Note]] = [
            .startListening: [Note(e5, at: 0, for: 0.100), Note(a5, at: 0.062, for: 0.142)],
            .stopListening: [Note(g5, at: 0, for: 0.100), Note(c5, at: 0.074, for: 0.146)],
            .mute: [Note(d5, at: 0, for: 0.078, gain: 0.70), Note(a4, at: 0.048, for: 0.108, gain: 0.65)],
            .unmute: [Note(a4, at: 0, for: 0.063), Note(e5, at: 0.038, for: 0.103)],
            .send: [Note(c5, at: 0, for: 0.075), Note(e5, at: 0.041, for: 0.075), Note(g5, at: 0.082, for: 0.111)],
            .clear: [Note(f5, at: 0, for: 0.043, gain: 0.68), Note(c5, at: 0.026, for: 0.064, gain: 0.60)],
            .stopSpeaking: [Note(e5, at: 0, for: 0.070)],
            .readAloud: [Note(c5, at: 0, for: 0.072, gain: 0.72), Note(g5, at: 0.046, for: 0.118, gain: 0.68)],
        ]
        chimes = notes.mapValues(Self.renderWAV)
        super.init()
    }

    func play(_ kind: SoundCueKind) {
        guard enabled, let data = chimes[kind], let player = try? AVAudioPlayer(data: data) else { return }
        players.removeAll { !$0.isPlaying }
        // Three players at 0.32 leave headroom even when their PCM peaks align.
        if players.count == 3 { players.removeFirst().stop() }
        player.volume = 0.32
        player.delegate = self
        if player.play() { players.append(player) }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        players.removeAll { $0 === player }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        players.removeAll { $0 === player }
    }

    private static func renderWAV(_ notes: [Note]) -> Data {
        let rate = Double(sampleRate)
        let duration = notes.map { $0.onset + $0.duration }.max() ?? 0
        var samples = [Double](repeating: 0, count: Int((duration * rate).rounded(.up)))

        for note in notes {
            let onset = Int((note.onset * rate).rounded(.down))
            let count = Int((note.duration * rate).rounded(.down))
            let angularFrequency = 2 * Double.pi * note.frequency
            for frame in 0..<count {
                let time = Double(frame) / rate
                let attack = 0.5 - 0.5 * cos(.pi * min(time / 0.004, 1))
                let decay = exp(-5 * time / note.duration)
                let releaseTime = Double(count - 1 - frame) / rate
                let release = 0.5 - 0.5 * cos(.pi * min(releaseTime / 0.012, 1))
                let phase = angularFrequency * time
                let waveform = 0.88 * sin(phase) + 0.12 * sin(2 * phase)
                samples[onset + frame] += note.gain * attack * decay * release * waveform
            }
        }

        let byteCount = UInt32(samples.count * MemoryLayout<Int16>.size)
        var wav = Data(capacity: 44 + Int(byteCount))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36) + byteCount)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        appendLE(UInt32(16)) // PCM format chunk size
        appendLE(UInt16(1)) // PCM
        appendLE(UInt16(1)) // mono
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2)) // bytes per second
        appendLE(UInt16(2)) // bytes per frame
        appendLE(UInt16(16)) // bits per sample
        wav.append(contentsOf: "data".utf8)
        appendLE(byteCount)
        for sample in samples {
            appendLE(Int16(clamping: Int((sample * Double(Int16.max)).rounded())))
        }
        return wav
    }
}
