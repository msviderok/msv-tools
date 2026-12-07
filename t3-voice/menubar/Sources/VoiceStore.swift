import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Observation
import SwiftUI

@Observable
final class VoiceStore {
    var snapshot: DaemonSnapshot?
    private(set) var state: ListeningState = .stopped
    private(set) var inputLevel = 0.0
    private(set) var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    private(set) var daemonReachable = false
    private(set) var hasConnected = false
    var inputMonitoringGranted = false
    var inputMonitoringAllowed = false
    var accessibilityGranted = false
    private(set) var whisperReachable = false
    private(set) var neuralTTSReachable = false
    private(set) var isSpeaking = false
    private(set) var isUpdatingConfig = false
    private(set) var configError: String?
    private(set) var learningCommand: String?
    private(set) var lastLearnFeedback: [String: LearnTriggerFeedback] = [:]

    struct LearnTriggerFeedback: Equatable {
        let message: String
        let isError: Bool
    }
    var showTeleprompterHUD = UserDefaults.standard.object(forKey: "T3VoiceShowTeleprompter") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showTeleprompterHUD, forKey: "T3VoiceShowTeleprompter")
            onStateChange?()
        }
    }
    var pauseMediaDuringDictation = UserDefaults.standard.object(forKey: "pauseMediaDuringDictation") as? Bool ?? true {
        didSet {
            guard oldValue != pauseMediaDuringDictation else { return }
            UserDefaults.standard.set(pauseMediaDuringDictation, forKey: "pauseMediaDuringDictation")
            updateDictationMediaLease()
        }
    }
    var onResetTeleprompterFrame: (() -> Void)?
    var onStateChange: (() -> Void)?
    var soundCuesEnabled: Bool {
        get { soundCuePlayer.enabled }
        set { soundCuePlayer.enabled = newValue }
    }

    private let baseURL = URL(string: "http://127.0.0.1:8179")!
    private var healthTask: Task<Void, Never>?
    private let focusMonitor = T3FocusedThreadMonitor()
    private var focusSyncTask: Task<Void, Never>?
    private var focusSyncRequested = false
    private var focusRefreshRequested = false
    private var lastPostedFocus: String?
    private var focusedTitle: String?
    private var focusedProject: String?
    private var configRevision = 0
    private var pollTask: Task<Void, Never>?
    private var microphoneRequest: Task<Bool, Never>?
    private var isTogglingListening = false
    private var disconnectedAt: ContinuousClock.Instant?
    private var reportedDisconnection = false
    private var attemptedRecovery = false
    private var lastSpokenSummaryID: UInt64?
    private var lastSoundCueID: UInt64?
    private var lastStopSpeakingSeq: UInt64?
    private struct NeuralTTSHealth: Decodable {
        let ok: Bool
        let engine: String
        let voices: Set<String>
    }

    private let mediaPlayback: MediaPlaybackCoordinator
    private let speaker: SpeechSpeaker
    private let soundCuePlayer = SoundCuePlayer()
    private var dictationMediaTask: Task<Void, Never>?
    private var speechGateTask: Task<Bool, Never>?
    private var lastNotificationID: UInt64 = 0
    private var isShuttingDown = false
    let banner = BannerPanelController()
    var onDaemonRecoveryNeeded: (() -> Bool)?
    var onDaemonLoss: ((String) -> Void)?
    var onSTTModelChanged: ((DictationModel) -> Void)?

    var sttModel: DictationModel = DictationModel.current {
        didSet {
            guard sttModel != oldValue else { return }
            UserDefaults.standard.set(sttModel.rawValue, forKey: "T3Voice.sttModel")
            onSTTModelChanged?(sttModel)
        }
    }

    init(mediaPlayback: MediaPlaybackCoordinator) {
        self.mediaPlayback = mediaPlayback
        speaker = SpeechSpeaker(mediaPlayback: mediaPlayback)
        speaker.onSpeakingChanged = { [weak self] speaking in
            self?.speakingChanged(speaking)
        }
        speaker.preparePlayback = { [weak self] in
            await self?.speechGateTask?.value ?? false
        }
    }

    var microphoneAuthorized: Bool {
        microphoneStatus == .authorized
    }

    var menuBarTitle: String {
        state == .muted ? "Muted" : ""
    }

    private func refreshMicrophoneStatus() {
        let current = AVCaptureDevice.authorizationStatus(for: .audio)
        if microphoneStatus != current { microphoneStatus = current }
    }

    func requestMicrophoneAccess() async -> Bool {
        if let microphoneRequest { return await microphoneRequest.value }
        refreshMicrophoneStatus()
        guard microphoneStatus == .notDetermined else { return microphoneAuthorized }

        let request = Task { await AVCaptureDevice.requestAccess(for: .audio) }
        microphoneRequest = request
        let granted = await request.value
        refreshMicrophoneStatus()
        microphoneRequest = nil
        return granted
    }

    func toggleListening() {
        guard !isTogglingListening else { return }
        isTogglingListening = true
        Task {
            defer { isTogglingListening = false }
            if state == .stopped {
                guard await requestMicrophoneAccess() else { return }
            }
            guard !isShuttingDown else { return }
            await send("toggle-listen")
        }
    }

    func startPolling() {
        focusMonitor.onTitleChanged = { [weak self] _ in self?.focusedWindowChanged() }
        focusMonitor.onProjectChanged = { [weak self] in self?.focusedWindowChanged() }
        focusMonitor.onAccessibilityChanged = { [weak self] granted in
            if self?.accessibilityGranted != granted { self?.accessibilityGranted = granted }
        }
        focusMonitor.start()
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                await fetchState()
                // Commands update state from their replies, so stopped polling can run less often.
                try? await Task.sleep(for: .milliseconds(state == .stopped ? 1_000 : 150))
            }
        }
        healthTask?.cancel()
        healthTask = Task {
            while !Task.isCancelled {
                refreshMicrophoneStatus()
                let monitoring = CGPreflightListenEventAccess()
                if inputMonitoringAllowed != monitoring { inputMonitoringAllowed = monitoring }

                async let whisper = Self.healthData(at: URL(string: "http://127.0.0.1:8178/health")!)
                async let neural = Self.healthData(at: SpeechSpeaker.baseURL.appending(path: "health"))
                let (whisperData, neuralData) = await (whisper, neural)
                guard !Task.isCancelled else { return }
                let whisperOnline = whisperData != nil
                if whisperReachable != whisperOnline { whisperReachable = whisperOnline }
                let health = neuralData.flatMap { try? JSONDecoder().decode(NeuralTTSHealth.self, from: $0) }
                let neuralOnline = health?.ok == true && health?.engine == SpeechSpeaker.engine
                if neuralTTSReachable != neuralOnline { neuralTTSReachable = neuralOnline }
                if neuralOnline, let voices = health?.voices, speaker.supportedVoiceIDs != voices {
                    speaker.supportedVoiceIDs = voices
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private nonisolated static func healthData(at url: URL) async -> Data? {
        let request = URLRequest(url: url, timeoutInterval: 1)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    func stopPolling() {
        isShuttingDown = true
        focusMonitor.stop()
        focusSyncTask?.cancel()
        stopSpeaking()
        updateDictationMediaLease()
        pollTask?.cancel()
        healthTask?.cancel()
        pollTask = nil
        healthTask = nil
    }

    private func updateDictationMediaLease() {
        dictationMediaTask?.cancel()
        dictationMediaTask = nil
        guard !isShuttingDown, state == .listening, pauseMediaDuringDictation else {
            mediaPlayback.release(.dictation)
            return
        }
        mediaPlayback.hold(.dictation)
        dictationMediaTask = Task { [mediaPlayback] in
            await mediaPlayback.acquire(.dictation, enabled: true)
        }
    }

    func resetTeleprompterFrame() {
        onResetTeleprompterFrame?()
    }

    var autoMuteAfterSend: Binding<Bool> {
        Binding(
            get: { self.snapshot?.autoMuteAfterSend ?? true },
            set: { enabled in
                Task { _ = await self.updateConfig(ConfigPatch(autoMuteAfterSend: enabled)) }
            }
        )
    }

    var readAloudOnComplete: Binding<Bool> {
        Binding(
            get: { self.snapshot?.readAloudOnComplete ?? true },
            set: { enabled in
                Task { _ = await self.updateConfig(ConfigPatch(readAloudOnComplete: enabled)) }
            }
        )
    }

    var autoFollowActiveThread: Binding<Bool> {
        Binding(
            get: { self.snapshot.map { $0.lockedThreadId == nil && $0.autoFollowActiveThread } ?? true },
            set: { enabled in
                Task { _ = await self.updateConfig(ConfigPatch(autoFollowActiveThread: enabled)) }
            }
        )
    }

    private func focusedWindowChanged() {
        guard focusedTitle != focusMonitor.title || focusedProject != focusMonitor.project else { return }
        focusedTitle = focusMonitor.title
        focusedProject = focusMonitor.project
        requestFocusSync(refreshThreads: focusedTitle != nil)
    }

    private func requestFocusSync(refreshThreads: Bool = false) {
        focusSyncRequested = true
        focusRefreshRequested = focusRefreshRequested || refreshThreads
        guard daemonReachable, focusSyncTask == nil else { return }
        focusSyncTask = Task {
            defer { focusSyncTask = nil }
            while focusSyncRequested, daemonReachable, !Task.isCancelled {
                let refresh = focusRefreshRequested
                focusSyncRequested = false
                focusRefreshRequested = false
                await syncFocusedThread(refreshThreads: refresh)
            }
        }
    }

    private func syncFocusedThread(refreshThreads: Bool) async {
        let title = focusedTitle
        let project = focusedProject
        let currentProject = snapshot?.activeProject
        var threads = project == nil || project == currentProject ? snapshot?.threads ?? [] : []
        if refreshThreads, let title, matchingThread(title, in: threads) == nil {
            var request = URLRequest(
                url: baseURL.appending(path: project == nil ? "refresh" : "active-window"),
                timeoutInterval: 3
            )
            request.httpMethod = "POST"
            if let project {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try? JSONEncoder().encode(["project": project])
            }
            if let (data, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let refreshed = try? JSONDecoder().decode(DaemonResponse.self, from: data) {
                threads = refreshed.snapshot.threads
            }
        }

        guard !Task.isCancelled, daemonReachable, title == focusedTitle, project == focusedProject else { return }
        let id = title.flatMap { matchingThread($0, in: threads)?.id }
        guard id != lastPostedFocus else { return }
        var request = URLRequest(url: baseURL.appending(path: "focused-thread"), timeoutInterval: 3)
        request.httpMethod = "POST"
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data((id ?? "").utf8)
        if let (_, response) = try? await URLSession.shared.data(for: request),
           (response as? HTTPURLResponse)?.statusCode == 200, daemonReachable {
            lastPostedFocus = id
        }
    }

    private func matchingThread(_ title: String, in threads: [T3Thread]) -> T3Thread? {
        let settled = [
            "idle", "waiting", "completed", "failed", "interrupted",
            "settled", "archived", "canceled", "cancelled"
        ]
        var newestMatch: T3Thread?
        // The daemon lists threads newest first.
        for thread in threads where thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(title) == .orderedSame {
            if !settled.contains(thread.status.lowercased()) { return thread }
            if newestMatch == nil { newestMatch = thread }
        }
        return newestMatch
    }

    var speechAccent: SpeechAccent {
        get { speaker.accent }
        set { speaker.accent = newValue }
    }

    var speechVoice: String {
        get { speaker.voice }
        set { speaker.voice = newValue }
    }

    var speechEngine: SpeechEngine {
        get { speaker.engine }
        set { speaker.engine = newValue }
    }

    var speechStyle: SpeechStyle {
        get { speaker.style }
        set { speaker.style = newValue }
    }

    var speechSpeed: Double {
        get { speaker.speed }
        set { speaker.speed = newValue }
    }

    var pauseMediaDuringReadAloud: Bool {
        get { speaker.pauseMediaDuringReadAloud }
        set { speaker.pauseMediaDuringReadAloud = newValue }
    }

    var availableSpeechVoices: [SpeechVoice] { speaker.availableVoices }
    var speechPlaybackError: String? { speaker.playbackError }

    func testVoice() {
        speaker.speak("Everything is ready. Take a moment to listen, and see how this voice feels to you.")
    }

    func stopSpeaking() {
        speaker.stop()
    }

    private func speakingChanged(_ speaking: Bool) {
        isSpeaking = speaking
        let previous = speechGateTask
        speechGateTask = Task { [baseURL] in
            // Preserve transition order even when speech is stopped before the daemon replies.
            _ = await previous?.value
            if !speaking {
                // Let audio already in the output pipeline drain.
                try? await Task.sleep(for: .milliseconds(180))
            }
            var request = URLRequest(url: baseURL.appending(path: "speaking"), timeoutInterval: 1)
            request.httpMethod = "POST"
            request.httpBody = Data(String(speaking).utf8)
            for _ in 0..<2 {
                if let (_, response) = try? await URLSession.shared.data(for: request),
                   (response as? HTTPURLResponse)?.statusCode == 200 {
                    return true
                }
            }
            return false
        }
    }

    @discardableResult
    func updateConfig(_ patch: ConfigPatch) async -> Bool {
        guard !isShuttingDown, !isUpdatingConfig else { return false }
        isUpdatingConfig = true
        configError = nil
        configRevision += 1
        defer {
            configRevision += 1
            isUpdatingConfig = false
        }
        var request = URLRequest(url: baseURL.appending(path: "config"), timeoutInterval: 3)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONEncoder().encode(patch)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !isShuttingDown else { return false }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                let payload = try? JSONDecoder().decode([String: String].self, from: data)
                configError = payload?["error"] ?? "Could not save settings."
                return false
            }
            accept(try JSONDecoder().decode(DaemonResponse.self, from: data))
            return true
        } catch {
            configError = "Could not save settings. Check the voice daemon and try again."
            return false
        }
    }

    func learnTrigger(command: String) async {
        guard !isShuttingDown, learningCommand == nil else { return }
        guard await requestMicrophoneAccess() else {
            lastLearnFeedback[command] = LearnTriggerFeedback(
                message: "Microphone access is required to learn a phrase.",
                isError: true
            )
            return
        }
        guard !isShuttingDown else { return }

        learningCommand = command
        lastLearnFeedback[command] = nil
        configError = nil
        defer { learningCommand = nil }

        struct LearnRequest: Encodable {
            let command: String
            let durationMs: Int
            let save: Bool
        }

        var request = URLRequest(url: baseURL.appending(path: "learn-trigger"), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONEncoder().encode(
                LearnRequest(command: command, durationMs: 2500, save: true)
            )
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !isShuttingDown else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                let payload = try? JSONDecoder().decode([String: String].self, from: data)
                lastLearnFeedback[command] = LearnTriggerFeedback(
                    message: payload?["error"] ?? "Could not learn trigger phrase.",
                    isError: true
                )
                return
            }
            let result = try JSONDecoder().decode(LearnTriggerResponse.self, from: data)
            if result.heard.isEmpty {
                lastLearnFeedback[command] = LearnTriggerFeedback(
                    message: "Didn't catch anything — try speaking clearly.",
                    isError: true
                )
            } else if result.added {
                lastLearnFeedback[command] = LearnTriggerFeedback(
                    message: "Heard: \"\(result.heard)\" (added)",
                    isError: false
                )
            } else {
                lastLearnFeedback[command] = LearnTriggerFeedback(
                    message: "Heard: \"\(result.heard)\" (already matched)",
                    isError: false
                )
            }
            await fetchState()
        } catch {
            lastLearnFeedback[command] = LearnTriggerFeedback(
                message: "Could not reach the voice daemon.",
                isError: true
            )
        }
    }

    func clearAliases(command: String) async {
        guard !isShuttingDown, !isUpdatingConfig else { return }
        configError = nil

        struct ClearRequest: Encodable {
            let command: String
        }

        var request = URLRequest(url: baseURL.appending(path: "clear-aliases"), timeoutInterval: 3)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONEncoder().encode(ClearRequest(command: command))
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !isShuttingDown else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                let payload = try? JSONDecoder().decode([String: String].self, from: data)
                configError = payload?["error"] ?? "Could not clear learned phrases."
                return
            }
            _ = try? JSONDecoder().decode(ClearAliasesResponse.self, from: data)
            lastLearnFeedback[command] = nil
            await fetchState()
        } catch {
            configError = "Could not clear learned phrases. Check the voice daemon and try again."
        }
    }

    func removeAlias(command: String, alias: String) async {
        guard let trigger = TriggerCommand(rawValue: command), let snapshot else { return }
        let updated = snapshot.aliases(for: trigger).filter { $0 != alias }
        _ = await updateConfig(ConfigPatch.aliases(updated, for: trigger))
    }

    private func accept(_ response: DaemonResponse) {
        let decoded = response.snapshot
        let level = decoded.state == .listening ? response.inputLevel : 0
        if inputLevel != level { inputLevel = level }
        if state != decoded.state {
            state = decoded.state
            updateDictationMediaLease()
            onStateChange?()
        }
        let threadListChanged = snapshot?.threads != decoded.threads
            || snapshot?.activeProject != decoded.activeProject
        if snapshot != decoded {
            snapshot = decoded
        }
        if threadListChanged { requestFocusSync() }
        if let lastSpokenSummaryID {
            if let summary = decoded.lastSpokenSummary, summary.id > lastSpokenSummaryID {
                self.lastSpokenSummaryID = summary.id
                if summary.manual == true || (decoded.readAloudOnComplete && summary.threadId == decoded.targetThreadId) {
                    speaker.speak(summary.text)
                }
            }
        } else {
            lastSpokenSummaryID = decoded.lastSpokenSummary?.id ?? 0
        }
        if let lastStopSpeakingSeq, decoded.stopSpeakingSeq > lastStopSpeakingSeq {
            self.lastStopSpeakingSeq = decoded.stopSpeakingSeq
            stopSpeaking()
        } else {
            lastStopSpeakingSeq = decoded.stopSpeakingSeq
        }
        if let lastSoundCueID {
            if let cue = decoded.lastSoundCue, cue.id > lastSoundCueID {
                self.lastSoundCueID = cue.id
                if !isShuttingDown { soundCuePlayer.play(cue.kind) }
            }
        } else {
            lastSoundCueID = decoded.lastSoundCue?.id ?? 0
        }
        if let notification = decoded.lastNotification, notification.id > lastNotificationID {
            lastNotificationID = notification.id
            banner.show(kind: notification.kind, title: notification.title, body: notification.body)
        }
    }

    func fetchState() async {
        guard !isUpdatingConfig else { return }
        let revision = configRevision
        let request = URLRequest(url: baseURL.appending(path: "state"), timeoutInterval: 1)
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard !isShuttingDown, revision == configRevision else { return }
            let decoded = try JSONDecoder().decode(DaemonResponse.self, from: data)
            let reconnected = !daemonReachable
            daemonReachable = true
            hasConnected = true
            disconnectedAt = nil
            reportedDisconnection = false
            attemptedRecovery = false
            if reconnected { lastPostedFocus = decoded.snapshot.focusedThreadId }
            accept(decoded)
            if reconnected { requestFocusSync(refreshThreads: focusedTitle != nil) }
        } catch {
            guard !isShuttingDown, revision == configRevision else { return }
            daemonReachable = false
            if inputLevel != 0 { inputLevel = 0 }
            onStateChange?()
            guard hasConnected, !reportedDisconnection else { return }
            let now = ContinuousClock.now
            if !attemptedRecovery {
                attemptedRecovery = true
                if onDaemonRecoveryNeeded?() == true {
                    disconnectedAt = now
                    return
                }
            }
            let began = disconnectedAt ?? now
            disconnectedAt = began
            let gracePeriod: Duration = .seconds(8)
            if now - began > gracePeriod {
                reportedDisconnection = true
                onDaemonLoss?("The local API at 127.0.0.1:8179 stopped responding. Last error: \(error.localizedDescription)")
            }
        }
    }

    func post(_ endpoint: String, body: String? = nil) {
        Task { await send(endpoint, body: body) }
    }

    private func send(_ endpoint: String, body: String? = nil) async {
        let revision = configRevision
        var req = URLRequest(url: baseURL.appending(path: endpoint))
        req.httpMethod = "POST"
        if let body {
            req.httpBody = body.data(using: .utf8)
        }
        if let (data, _) = try? await URLSession.shared.data(for: req),
           !isShuttingDown, !isUpdatingConfig, revision == configRevision,
           let decoded = try? JSONDecoder().decode(DaemonResponse.self, from: data) {
            accept(decoded)
        }
    }
}
