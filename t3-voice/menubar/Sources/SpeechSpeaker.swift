import AVFoundation
import NaturalLanguage
import Observation
import OSLog

enum SpeechAccent: String, CaseIterable {
    case american = "en-us"
    case british = "en-gb"
    case australian = "en-au"

    var title: String {
        switch self {
        case .american: "American"
        case .british: "British"
        case .australian: "Australian"
        }
    }

    var systemLanguage: String {
        switch self {
        case .american: "en-US"
        case .british: "en-GB"
        case .australian: "en-AU"
        }
    }
}

enum SpeechEngine: String, CaseIterable, Identifiable {
    case qwen3
    case csm

    var id: String { rawValue }
    var title: String {
        switch self {
        case .qwen3: return "Qwen3-TTS"
        case .csm: return "Sesame CSM-1B"
        }
    }
}

enum SpeechStyle: String, CaseIterable {
    case conversational
    case calm
    case crisp
    case warm

    var title: String { rawValue.capitalized }
}

struct SpeechVoice: Identifiable {
    let id: String
    let title: String

    static let presets: [Self] = [
        .init(id: "aiden", title: "Aiden — Clear"),
        .init(id: "ryan", title: "Ryan — Lively"),
        .init(id: "serena", title: "Serena — Gentle"),
        .init(id: "vivian", title: "Vivian — Bright")
    ]
}

@MainActor
@Observable
final class SpeechSpeaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let baseURL = URL(string: "http://127.0.0.1:8181")!
    static let speedRange = 0.8...1.4
    static let engine = "qwen3-tts"
    private static let defaultSpeed = 1.0

    private struct SynthesisRequest: Encodable, Sendable {
        let text: String
        let engine: String
        let voice: String
        let accent: String
        let style: String
        let speed: Double
    }

    private enum PlaybackError: Error {
        case invalidResponse
        case audioUnavailable
        case echoGuardUnavailable
    }

    private let logger = Logger(subsystem: "dev.msv.t3-voice", category: "Speech")
    private let synthesizer = AVSpeechSynthesizer()
    private let mediaPlayback: MediaPlaybackCoordinator
    private var utterance: AVSpeechUtterance?
    private var player: AVAudioPlayer?
    private var streamEngine: AVAudioEngine?
    private var streamPlayerNode: AVAudioPlayerNode?
    private var playbackTask: Task<Void, Never>?
    private var chunkCompletion: CheckedContinuation<Void, any Error>?

    private(set) var isSpeaking = false {
        didSet {
            if oldValue != isSpeaking { onSpeakingChanged?(isSpeaking) }
        }
    }
    private(set) var playbackError: String?
    var onSpeakingChanged: ((Bool) -> Void)?
    var preparePlayback: (() async -> Bool)?

    var accent: SpeechAccent {
        didSet { UserDefaults.standard.set(accent.rawValue, forKey: "speechAccent") }
    }
    var voice: String {
        didSet { UserDefaults.standard.set(voice, forKey: "speechVoice") }
    }
    var engine: SpeechEngine {
        didSet { UserDefaults.standard.set(engine.rawValue, forKey: "speechEngine") }
    }
    var style: SpeechStyle {
        didSet { UserDefaults.standard.set(style.rawValue, forKey: "speechStyle") }
    }
    var speed: Double {
        didSet { UserDefaults.standard.set(speed, forKey: "speechSpeed") }
    }
    var pauseMediaDuringReadAloud = UserDefaults.standard.object(forKey: "pauseMediaDuringReadAloud") as? Bool ?? true {
        didSet { UserDefaults.standard.set(pauseMediaDuringReadAloud, forKey: "pauseMediaDuringReadAloud") }
    }
    var supportedVoiceIDs: Set<String>? {
        didSet {
            if !availableVoices.contains(where: { $0.id == voice }), let fallback = availableVoices.first {
                voice = fallback.id
            }
        }
    }
    var availableVoices: [SpeechVoice] {
        SpeechVoice.presets.filter { supportedVoiceIDs?.contains($0.id) ?? true }
    }

    init(mediaPlayback: MediaPlaybackCoordinator) {
        self.mediaPlayback = mediaPlayback
        let defaults = UserDefaults.standard
        let accent = defaults.string(forKey: "speechAccent").flatMap(SpeechAccent.init(rawValue:)) ?? .american
        let savedVoice = defaults.string(forKey: "speechVoice")
        let savedSpeed = defaults.object(forKey: "speechSpeed") as? Double ?? Self.defaultSpeed
        self.accent = accent
        voice = SpeechVoice.presets.first(where: { $0.id == savedVoice })?.id
            ?? (accent == .british ? "ryan" : "aiden")
        engine = defaults.string(forKey: "speechEngine").flatMap(SpeechEngine.init(rawValue:)) ?? .qwen3
        style = defaults.string(forKey: "speechStyle").flatMap(SpeechStyle.init(rawValue:)) ?? .conversational
        speed = savedSpeed.isFinite
            ? min(Self.speedRange.upperBound, max(Self.speedRange.lowerBound, savedSpeed)) : Self.defaultSpeed
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        let chunks = Self.speechChunks(text)
        guard !chunks.isEmpty else { return }
        cancelAudio()
        if !isSpeaking { mediaPlayback.hold(.readAloud) }
        playbackError = nil
        let payloads = chunks.map {
            SynthesisRequest(text: $0, engine: engine.rawValue, voice: voice, accent: accent.rawValue, style: style.rawValue, speed: speed)
        }
        let systemLanguage = accent.systemLanguage
        isSpeaking = true
        playbackTask = Task { [weak self] in
            guard let self else { return }
            do {
                var prepared = false
                for payload in payloads {
                    try Task.checkCancellation()
                    let streamed = try await playStreamingChunk(payload) {
                        guard !prepared else { return }
                        let ready = await self.preparePlayback?() ?? true
                        try Task.checkCancellation()
                        guard ready else { throw PlaybackError.echoGuardUnavailable }
                        await self.mediaPlayback.acquire(.readAloud, enabled: self.pauseMediaDuringReadAloud)
                        try Task.checkCancellation()
                        prepared = true
                    }
                    if !streamed {
                        if !prepared {
                            let ready = await preparePlayback?() ?? true
                            try Task.checkCancellation()
                            guard ready else { throw PlaybackError.echoGuardUnavailable }
                            await mediaPlayback.acquire(.readAloud, enabled: pauseMediaDuringReadAloud)
                            try Task.checkCancellation()
                            prepared = true
                        }
                        try await playChunk(payload, wav: nil, language: systemLanguage)
                    }
                    try Task.checkCancellation()
                }
                finish()
            } catch {
                guard !Task.isCancelled else { return }
                failPlayback(error)
            }
        }
    }

    func stop() {
        cancelAudio()
        finish()
    }

    private func cancelAudio() {
        playbackTask?.cancel()
        playbackTask = nil
        player?.stop()
        player = nil
        stopStreamEngine()
        if utterance != nil { synthesizer.stopSpeaking(at: .immediate) }
        utterance = nil
        let completion = chunkCompletion
        chunkCompletion = nil
        completion?.resume(throwing: CancellationError())
    }

    private func stopStreamEngine() {
        streamPlayerNode?.stop()
        streamEngine?.stop()
        streamPlayerNode = nil
        streamEngine = nil
    }

    private static func speechChunks(_ text: String) -> [String] {
        // Synthesize normal summaries in a single request so neural TTS keeps one
        // consistent cadence/speed with no mid-summary synthesis pause.
        let maxChunkLength = 1200
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        guard text.count > maxChunkLength else { return [text] }

        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var chunks: [String] = []
        var chunk = ""
        for range in tokenizer.tokens(for: text.startIndex..<text.endIndex) {
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            let combined = chunk.isEmpty ? sentence : "\(chunk) \(sentence)"
            if combined.count <= maxChunkLength {
                chunk = combined
                continue
            }
            if !chunk.isEmpty {
                chunks.append(chunk)
            }
            var remaining = sentence[...]
            while remaining.count > maxChunkLength {
                let window = remaining.prefix(maxChunkLength + 1)
                let end = window.indices.last(where: { window[$0].isWhitespace })
                    ?? remaining.index(remaining.startIndex, offsetBy: maxChunkLength)
                chunks.append(String(remaining[..<end]))
                remaining = remaining[end...].drop(while: \.isWhitespace)
            }
            chunk = String(remaining)
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        return chunks
    }

    private func playStreamingChunk(
        _ payload: SynthesisRequest,
        onBeforeAudio: () async throws -> Void
    ) async throws -> Bool {
        var request = URLRequest(url: Self.baseURL.appending(path: "synthesize/stream"), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await URLSession.shared.bytes(for: request)
        } catch let error as URLError where
            error.code == .cannotConnectToHost ||
            error.code == .timedOut ||
            error.code == .networkConnectionLost ||
            error.code == .notConnectedToInternet {
            logger.warning("Neural TTS stream unavailable (\(error.code.rawValue)); falling back to system voice")
            return false
        }

        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              http.mimeType == "audio/pcm" else {
            return false
        }

        let sampleRate = Double(http.value(forHTTPHeaderField: "X-Sample-Rate") ?? "") ?? 24000
        let channels = AVAudioChannelCount(Int(http.value(forHTTPHeaderField: "X-Channels") ?? "") ?? 1)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        ) else {
            return false
        }

        try await onBeforeAudio()

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        timePitch.rate = Float(min(Self.speedRange.upperBound, max(Self.speedRange.lowerBound, payload.speed)))
        engine.attach(node)
        engine.attach(timePitch)
        engine.connect(node, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        try engine.start()
        streamEngine = engine
        streamPlayerNode = node
        defer { stopStreamEngine() }

        let bytesPerFrame = Int(channels) * 2
        let targetChunkBytes = max(bytesPerFrame * 2400, 9600) // ~100ms chunks
        var bufferBytes = Data()
        bufferBytes.reserveCapacity(targetChunkBytes + 4096)
        var started = false
        @MainActor
        final class DrainState {
            var scheduled = 0
            var finished = 0
            var continuation: CheckedContinuation<Void, Never>?
        }
        let drain = DrainState()

        func schedule(_ data: Data) {
            let frameCount = data.count / bytesPerFrame
            guard frameCount > 0,
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
                  let channelData = pcm.floatChannelData else { return }
            pcm.frameLength = AVAudioFrameCount(frameCount)
            data.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                let chCount = Int(channels)
                for f in 0..<frameCount {
                    for c in 0..<chCount {
                        let s = Int16(littleEndian: samples[f * chCount + c])
                        channelData[c][f] = Float(s) / 32768.0
                    }
                }
            }
            drain.scheduled += 1
            node.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { _ in
                Task { @MainActor in
                    drain.finished += 1
                    if drain.finished == drain.scheduled, let cont = drain.continuation {
                        drain.continuation = nil
                        cont.resume()
                    }
                }
            }
            if !started {
                node.play()
                started = true
            }
        }

        for try await byte in bytes {
            try Task.checkCancellation()
            bufferBytes.append(byte)
            if bufferBytes.count >= targetChunkBytes {
                let aligned = (bufferBytes.count / bytesPerFrame) * bytesPerFrame
                let chunk = bufferBytes.prefix(aligned)
                schedule(Data(chunk))
                bufferBytes.removeFirst(aligned)
            }
        }

        if bufferBytes.count >= bytesPerFrame {
            let aligned = (bufferBytes.count / bytesPerFrame) * bytesPerFrame
            schedule(Data(bufferBytes.prefix(aligned)))
        }

        if drain.scheduled > drain.finished {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if drain.finished >= drain.scheduled {
                    cont.resume()
                } else {
                    drain.continuation = cont
                }
            }
        }
        return started
    }

    private func prefetch(_ payload: SynthesisRequest?) async throws -> Data? {
        guard let payload else { return nil }
        try Task.checkCancellation()
        return try await synthesize(payload)
    }

    private func playChunk(_ payload: SynthesisRequest, wav: Data?, language: String) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, any Error>) in
            do {
                if let wav {
                    let next = try AVAudioPlayer(data: wav)
                    next.delegate = self
                    chunkCompletion = completion
                    player = next
                    guard next.play() else {
                        completeChunk(successfully: false)
                        return
                    }
                } else {
                    chunkCompletion = completion
                    speakWithSystemVoice(payload, language: language)
                }
            } catch {
                completion.resume(throwing: error)
            }
        }
    }

    private func synthesize(_ payload: SynthesisRequest) async throws -> Data? {
        var request = URLRequest(url: Self.baseURL.appending(path: "synthesize"), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200, http.mimeType == "audio/wav", !data.isEmpty else {
                throw PlaybackError.invalidResponse
            }
            return data
        } catch let error as URLError where
            error.code == .cannotConnectToHost ||
            error.code == .timedOut ||
            error.code == .networkConnectionLost ||
            error.code == .notConnectedToInternet {
            logger.warning("Neural TTS unavailable (\(error.code.rawValue)); falling back to system voice")
            return nil
        }
    }

    private func speakWithSystemVoice(_ payload: SynthesisRequest, language: String) {
        let next = AVSpeechUtterance(string: payload.text)
        next.voice = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == language && $0.quality.rawValue >= AVSpeechSynthesisVoiceQuality.enhanced.rawValue }
            .max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: language)
        next.rate = AVSpeechUtteranceDefaultSpeechRate * Float(payload.speed)
        utterance = next
        synthesizer.speak(next)
    }

    private func failPlayback(_ error: Error) {
        logger.error("Speech playback failed: \(String(describing: error), privacy: .public)")
        playbackError = (error as? PlaybackError) == .echoGuardUnavailable
            ? "Could not pause dictation for playback." : "Could not play speech. Check Neural TTS Server status."
        finish()
    }

    private func finish() {
        playbackTask = nil
        guard isSpeaking else { return }
        mediaPlayback.release(.readAloud)
        isSpeaking = false
    }

    private func completeChunk(successfully: Bool) {
        utterance = nil
        player = nil
        let completion = chunkCompletion
        chunkCompletion = nil
        if successfully {
            completion?.resume()
        } else {
            completion?.resume(throwing: PlaybackError.audioUnavailable)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finishUtterance(ObjectIdentifier(utterance), successfully: true)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishUtterance(ObjectIdentifier(utterance), successfully: false)
    }

    private nonisolated func finishUtterance(_ id: ObjectIdentifier, successfully: Bool) {
        Task { @MainActor [weak self] in
            guard let self, let utterance, ObjectIdentifier(utterance) == id else { return }
            completeChunk(successfully: successfully)
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finishPlayer(ObjectIdentifier(player), successfully: flag)
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        finishPlayer(ObjectIdentifier(player), successfully: false)
    }

    private nonisolated func finishPlayer(_ id: ObjectIdentifier, successfully: Bool) {
        Task { @MainActor [weak self] in
            guard let self, let player, ObjectIdentifier(player) == id else { return }
            completeChunk(successfully: successfully)
        }
    }
}
