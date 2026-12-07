import SwiftUI

enum DictationModel: String, CaseIterable, Identifiable {
    case parakeet = "parakeet"
    case cohereTranscribe2Nano = "cohere_transcribe_2_nano"
    case cohereTranscribe2 = "cohere_transcribe_2"
    case whisperTurbo = "whisper_turbo"
    case whisperCpp = "whisper_cpp"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .parakeet: "Parakeet TDT 0.6B (English)"
        case .cohereTranscribe2Nano: "Cohere Transcribe 2 Nano (450M)"
        case .cohereTranscribe2: "Cohere Transcribe 2 (2B)"
        case .whisperTurbo: "Whisper Large v3 Turbo (English)"
        case .whisperCpp: "Whisper.cpp (English)"
        }
    }

    var usesCohereVenv: Bool {
        self == .cohereTranscribe2Nano || self == .cohereTranscribe2
    }

    static var current: DictationModel {
        let raw = UserDefaults.standard.string(forKey: "T3Voice.sttModel") ?? ""
        return DictationModel(rawValue: raw) ?? .parakeet
    }
}

enum ListeningState: String, Decodable {
    case stopped
    case listening
    case muted

    var label: String {
        switch self {
        case .stopped: "Ready"
        case .listening: "Listening"
        case .muted: "Muted"
        }
    }

    var tint: Color {
        switch self {
        case .stopped: .secondary
        case .listening: .green
        case .muted: .orange
        }
    }

    var symbolName: String {
        switch self {
        case .stopped: "waveform.circle"
        case .listening: "waveform.circle.fill"
        case .muted: "mic.slash.circle.fill"
        }
    }
}

struct T3Thread: Identifiable, Decodable, Hashable {
    let id: String
    let title: String
    let status: String
}

struct VoiceNotification: Decodable, Equatable {
    enum Kind: String, Decodable, Equatable {
        case sentToT3 = "sent_to_t3"
        case copiedToClipboard = "copied_to_clipboard"
    }

    let id: UInt64
    let kind: Kind
    let title: String
    let body: String
}

struct SpokenSummary: Decodable, Equatable {
    let id: UInt64
    let threadId: String
    let runId: String
    let text: String
    let manual: Bool?
}

enum SoundCueKind: String, Decodable, Equatable {
    case startListening = "start_listening"
    case stopListening = "stop_listening"
    case mute
    case unmute
    case send
    case clear
    case stopSpeaking = "stop_speaking"
    case readAloud = "read_aloud"
}

struct SoundCueEvent: Decodable, Equatable {
    let id: UInt64
    let kind: SoundCueKind
}

enum TriggerCommand: String, CaseIterable, Identifiable, Codable, Hashable {
    case send
    case steer
    case clear
    case mute
    case unmute
    case stop
    case readAloud = "read_aloud"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .send: "Send"
        case .steer: "Steer"
        case .clear: "Clear"
        case .mute: "Mute"
        case .unmute: "Unmute"
        case .stop: "Stop"
        case .readAloud: "Read aloud"
        }
    }
}

struct LearnTriggerResponse: Decodable, Equatable {
    let heard: String
    let added: Bool
    let aliases: [String]
}

struct ClearAliasesResponse: Decodable, Equatable {
    let aliases: [String]
}

struct DaemonSnapshot: Decodable, Equatable {
    let appVersion: String?
    let state: ListeningState
    let statusMessage: String
    let transcriptBuffer: String
    let eventLog: [String]
    let lastNotification: VoiceNotification?
    let threads: [T3Thread]
    let inputDevices: [String]
    let lockedThreadId: String?
    let focusedThreadId: String?
    let autoFollowActiveThread: Bool
    let activeProject: String?
    let inputDevice: String?
    let triggerSend: String
    let triggerSteer: String
    let triggerClear: String
    let triggerMute: String
    let triggerUnmute: String
    let triggerStop: String?
    let triggerReadAloud: String?
    let aliasesSend: [String]?
    let aliasesSteer: [String]?
    let aliasesClear: [String]?
    let aliasesMute: [String]?
    let aliasesUnmute: [String]?
    let aliasesStop: [String]?
    let aliasesReadAloud: [String]?
    let silenceMs: Int?
    let autoMuteAfterSend: Bool
    let readAloudOnComplete: Bool
    let lastSpokenSummary: SpokenSummary?
    let lastSoundCue: SoundCueEvent?
    let stopSpeakingSeq: UInt64
    var focusedThread: T3Thread? {
        guard let focusedThreadId else { return nil }
        return threads.first { $0.id == focusedThreadId }
    }

    var targetThreadId: String? {
        lockedThreadId ?? focusedThread?.id ?? threads.first?.id
    }

    func aliases(for command: TriggerCommand) -> [String] {
        switch command {
        case .send: aliasesSend ?? []
        case .steer: aliasesSteer ?? []
        case .clear: aliasesClear ?? []
        case .mute: aliasesMute ?? []
        case .unmute: aliasesUnmute ?? []
        case .stop: aliasesStop ?? []
        case .readAloud: aliasesReadAloud ?? []
        }
    }
}

struct DaemonResponse: Decodable {
    let snapshot: DaemonSnapshot
    let inputLevel: Double

    private enum CodingKeys: String, CodingKey {
        case inputLevel
    }

    init(from decoder: Decoder) throws {
        snapshot = try DaemonSnapshot(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        inputLevel = try values.decodeIfPresent(Double.self, forKey: .inputLevel) ?? 0
    }
}

struct ConfigPatch: Encodable {
    enum InputDevice {
        case systemDefault
        case named(String)
    }

    var triggerSend: String?
    var triggerSteer: String?
    var triggerClear: String?
    var triggerMute: String?
    var triggerUnmute: String?
    var triggerStop: String?
    var triggerReadAloud: String?
    var aliasesSend: [String]?
    var aliasesSteer: [String]?
    var aliasesClear: [String]?
    var aliasesMute: [String]?
    var aliasesUnmute: [String]?
    var aliasesStop: [String]?
    var aliasesReadAloud: [String]?
    var silenceMs: Int?
    var autoMuteAfterSend: Bool?
    var readAloudOnComplete: Bool?
    var autoFollowActiveThread: Bool?
    var inputDevice: InputDevice?

    static func aliases(_ aliases: [String], for command: TriggerCommand) -> ConfigPatch {
        switch command {
        case .send: ConfigPatch(aliasesSend: aliases)
        case .steer: ConfigPatch(aliasesSteer: aliases)
        case .clear: ConfigPatch(aliasesClear: aliases)
        case .mute: ConfigPatch(aliasesMute: aliases)
        case .unmute: ConfigPatch(aliasesUnmute: aliases)
        case .stop: ConfigPatch(aliasesStop: aliases)
        case .readAloud: ConfigPatch(aliasesReadAloud: aliases)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case triggerSend, triggerSteer, triggerClear, triggerMute, triggerUnmute, triggerStop, triggerReadAloud
        case aliasesSend, aliasesSteer, aliasesClear, aliasesMute, aliasesUnmute, aliasesStop, aliasesReadAloud
        case silenceMs, autoMuteAfterSend, readAloudOnComplete, autoFollowActiveThread, inputDevice
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(triggerSend, forKey: .triggerSend)
        try values.encodeIfPresent(triggerSteer, forKey: .triggerSteer)
        try values.encodeIfPresent(triggerClear, forKey: .triggerClear)
        try values.encodeIfPresent(triggerMute, forKey: .triggerMute)
        try values.encodeIfPresent(triggerUnmute, forKey: .triggerUnmute)
        try values.encodeIfPresent(triggerStop, forKey: .triggerStop)
        try values.encodeIfPresent(triggerReadAloud, forKey: .triggerReadAloud)
        try values.encodeIfPresent(aliasesSend, forKey: .aliasesSend)
        try values.encodeIfPresent(aliasesSteer, forKey: .aliasesSteer)
        try values.encodeIfPresent(aliasesClear, forKey: .aliasesClear)
        try values.encodeIfPresent(aliasesMute, forKey: .aliasesMute)
        try values.encodeIfPresent(aliasesUnmute, forKey: .aliasesUnmute)
        try values.encodeIfPresent(aliasesStop, forKey: .aliasesStop)
        try values.encodeIfPresent(aliasesReadAloud, forKey: .aliasesReadAloud)
        try values.encodeIfPresent(silenceMs, forKey: .silenceMs)
        try values.encodeIfPresent(autoMuteAfterSend, forKey: .autoMuteAfterSend)
        try values.encodeIfPresent(readAloudOnComplete, forKey: .readAloudOnComplete)
        try values.encodeIfPresent(autoFollowActiveThread, forKey: .autoFollowActiveThread)
        switch inputDevice {
        case .systemDefault: try values.encodeNil(forKey: .inputDevice)
        case .named(let name): try values.encode(name, forKey: .inputDevice)
        case nil: break
        }
    }
}
