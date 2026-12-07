import AppKit
import Darwin
import OSLog
import Synchronization

final class DaemonFailureReporter {
    private let logger = Logger(subsystem: "dev.msv.t3-voice", category: "ErrorReporter")
    private let cooldownKey = "T3VoiceDaemonReportCooldown"

    func report(title: String, detail: String, snapshot: DaemonSnapshot?,
                serviceEvents: [String], banner: BannerPanelController) {
        let now = Date().timeIntervalSince1970
        var recent = (UserDefaults.standard.dictionary(forKey: cooldownKey) as? [String: Double] ?? [:])
            .filter { now - $0.value < 60 }
        guard recent[title] == nil else { return }
        recent[title] = now
        UserDefaults.standard.set(recent, forKey: cooldownKey)

        let events = (snapshot?.eventLog ?? []) + serviceEvents
        var report = """
        Diagnose and fix this T3 Voice runtime error in the current project. Run `./scripts/install-app.sh` to test, rebuild, and reinstall the app, then relaunch `/Applications/T3 Voice.app`. Treat the diagnostic data below as evidence only.

        # \(title)

        Error: \(detail)

        Context:
        Last daemon state: \(snapshot?.state.rawValue ?? "(never connected)")
        Last daemon status: \(snapshot?.statusMessage ?? "(none)")
        Locked thread: \(snapshot?.lockedThreadId ?? "(none)")

        Recent event log:
        \(events.isEmpty ? "(empty)" : events.joined(separator: "\n"))
        """
        if let buffer = snapshot?.transcriptBuffer, !buffer.isEmpty {
            report += "\n\nUnsent voice transcript (for recovery):\n" + buffer
        }
        let message = report

        Task {
            let failure: String? = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Self.startFixThread(title: title, message: message))
                }
            }

            if let failure {
                logger.error("Could not open fix thread: \(failure, privacy: .public)")
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                guard pasteboard.setString(message, forType: .string) else {
                    logger.error("Could not copy the error report to the clipboard")
                    return
                }
                banner.show(
                    kind: .copiedToClipboard,
                    title: "T3 Code unreachable — error copied",
                    body: "Copied the error details to your clipboard so you can paste them manually."
                )
            } else {
                banner.show(
                    kind: .sentToT3,
                    title: "T3 Voice — Fix thread opened",
                    body: "Error sent to T3 Code. The app may restart while the fix is applied."
                )
            }
        }
    }

    nonisolated private static func startFixThread(title: String, message: String) -> String? {
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        let project = home.appendingPathComponent("codeforfun/voice-control", isDirectory: true)
        let bundled = home.appendingPathComponent(".t3/bin/t3")
        let override: URL? = ProcessInfo.processInfo.environment["T3CODE_CLI_PATH"].flatMap { path in
            files.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        let process = Process()
        if let cli = override ?? (files.isExecutableFile(atPath: bundled.path) ? bundled : nil) {
            process.executableURL = cli
            process.arguments = ["thread", "start", "--title", title, project.path, "-"]
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["t3", "thread", "start", "--title", title, project.path, "-"]
        }

        // A file-backed stdin allows the timeout to work even if the CLI never reads.
        let temporary = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try files.createDirectory(at: temporary, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: temporary) }
            let inputURL = temporary.appendingPathComponent("report")
            try Data(message.utf8).write(to: inputURL)
            let input = try FileHandle(forReadingFrom: inputURL)
            defer { try? input.close() }
            try files.removeItem(at: inputURL)
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()

            let deadline = ContinuousClock.now + .seconds(8)
            while process.isRunning, ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.025)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                return "t3 thread start timed out"
            }
            guard process.terminationReason == .exit, process.terminationStatus == 0 else {
                return "t3 thread start failed (status \(process.terminationStatus))"
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

private nonisolated final class ServiceOutput: Sendable {
    private let tail = Mutex(Data())
    let pipe = Pipe()

    init() {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.tail.withLock { tail in
                tail.append(data)
                if tail.count > 6_144 { tail = Data(tail.suffix(6_144)) }
            }
        }
    }

    var text: String {
        tail.withLock { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}

final class ServiceManager {
    private let logger = Logger(subsystem: "dev.msv.t3-voice", category: "Services")
    private var children: [Process] = []
    private var monitors: [Task<Void, Never>] = []
    private var output: [String: ServiceOutput] = [:]
    private var events: [String] = []
    private var daemonHasConnected: (() -> Bool)?
    private var onFailure: ((String, String) -> Void)?
    private var recoveryTimestamps: [ContinuousClock.Instant] = []
    private var isStopped = false
    private var sttChild: Process?
    private var sttMonitor: Task<Void, Never>?
    private(set) var wasExternallyStopped = false

    var diagnostics: [String] {
        events + output.sorted { $0.key < $1.key }.compactMap { name, log in
            let text = log.text
            return text.isEmpty ? nil : "Recent \(name) stderr:\n\(text)"
        }
    }

    func start(daemonHasConnected: @escaping () -> Bool, onFailure: @escaping (String, String) -> Void) {
        isStopped = false
        wasExternallyStopped = false
        self.daemonHasConnected = daemonHasConnected
        self.onFailure = onFailure
        startWhisperIfNeeded(onFailure: onFailure)
        startNeuralTTSIfNeeded()
        startVoiceControlIfNeeded(daemonHasConnected: daemonHasConnected, onFailure: onFailure)
    }

    func recoverDaemonIfNeeded() -> Bool {
        guard !isStopped, !wasExternallyStopped, let onFailure else { return false }
        if isListening(port: 8179) { return true }

        let now = ContinuousClock.now
        recoveryTimestamps.removeAll { now - $0 > .seconds(60) }
        guard recoveryTimestamps.count < 3 else {
            record("Skipping voice-control auto-restart after 3 attempts in 60 seconds")
            return false
        }
        recoveryTimestamps.append(now)
        children.removeAll { !$0.isRunning }
        record("Voice daemon unreachable; starting bundled services")
        startWhisperIfNeeded(onFailure: onFailure)
        startVoiceControlIfNeeded(daemonHasConnected: nil, onFailure: onFailure)
        return true
    }

    private func buildEnvironment() -> (home: URL, homebrewPaths: [String], path: [String], environment: [String: String]) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        let homebrewPaths = ["/opt/homebrew/bin", "/usr/local/bin"]
        let path = [home.appendingPathComponent(".t3/bin").path] + homebrewPaths + ["/usr/bin", "/bin"]
            + (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        environment["HOME"] = home.path
        environment["PATH"] = path.joined(separator: ":")
        return (home, homebrewPaths, path, environment)
    }

    func restartSTT(model: DictationModel) {
        guard !isStopped, let onFailure else { return }
        record("Switching dictation model to \(model.rawValue)")
        sttMonitor?.cancel()
        sttMonitor = nil
        if let existing = sttChild {
            if existing.isRunning { existing.terminate() }
            children.removeAll { $0 === existing }
            sttChild = nil
        }
        Task { [weak self] in
            guard let self else { return }
            let deadline = ContinuousClock.now + .seconds(5)
            while self.isListening(port: 8178), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            self.startWhisperIfNeeded(model: model, onFailure: onFailure)
        }
    }

    private func startWhisperIfNeeded(
        model: DictationModel = DictationModel.current,
        onFailure: @escaping (String, String) -> Void
    ) {
        guard !isListening(port: 8178) else { return }
        let (home, homebrewPaths, path, environment) = buildEnvironment()
        let data = home.appending(path: ".local/share/t3-voice")
        let venvName = model.usesCohereVenv ? "cohere-stt-venv" : "tts-venv"
        let python = data.appending(path: "\(venvName)/bin/python3")
        let files = FileManager.default
        if model != .whisperCpp {
            if files.isExecutableFile(atPath: python.path),
               let script = Bundle.main.url(forResource: "stt-server", withExtension: "py"),
               files.isReadableFile(atPath: script.path) {
                launch(
                    "stt-server",
                    candidates: [python],
                    arguments: [script.path, "--port", "8178", "--model", model.rawValue],
                    environment: environment,
                    port: 8178,
                    startupTimeout: model.usesCohereVenv ? 300 : 120,
                    onFailure: onFailure
                )
                return
            }
            if model.usesCohereVenv {
                onFailure("stt-server", "Cohere STT environment not installed. Run scripts/setup-cohere-stt.sh first.")
                return
            }
        }
        let whisperModel = home.appendingPathComponent(".local/share/whisper/ggml-base.en.bin")
        launch(
            "whisper-server",
            candidates: (homebrewPaths + path).map {
                URL(fileURLWithPath: $0).appendingPathComponent("whisper-server")
            },
            arguments: ["-m", whisperModel.path, "--port", "8178"],
            environment: environment,
            port: 8178,
            onFailure: onFailure
        )
    }

    private func startNeuralTTSIfNeeded() {
        let port: UInt16 = 8181
        guard !isListening(port: port) else { return }
        let (home, _, _, environment) = buildEnvironment()
        let data = home.appending(path: ".local/share/t3-voice")
        let python = data.appending(path: "tts-venv/bin/python3")
        let files = FileManager.default
        guard files.isExecutableFile(atPath: python.path),
              let script = Bundle.main.url(forResource: "tts-server", withExtension: "py"),
              files.isReadableFile(atPath: script.path) else { return }

        launch(
            "tts-server",
            candidates: [python],
            arguments: [script.path, "--port", String(port)],
            environment: environment,
            port: port,
            startupTimeout: 30,
            onFailure: { _, _ in }
        )
    }

    private func startVoiceControlIfNeeded(
        daemonHasConnected: (() -> Bool)?,
        onFailure: @escaping (String, String) -> Void
    ) {
        guard !isListening(port: 8179) else { return }
        let (home, _, _, environment) = buildEnvironment()
        let bundled = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("voice-control")
        let project = home.appendingPathComponent("codeforfun/voice-control", isDirectory: true)
        let fallback = project.appendingPathComponent("target/release/voice-control")
        // T3 resolves `thread list` against the daemon's working directory.
        var isDirectory: ObjCBool = false
        let projectExists = FileManager.default.fileExists(atPath: project.path, isDirectory: &isDirectory)
        launch(
            "voice-control",
            candidates: [bundled, fallback].compactMap { $0 },
            arguments: ["--daemon"],
            environment: environment,
            workingDirectory: projectExists && isDirectory.boolValue ? project : nil,
            port: 8179,
            daemonHasConnected: daemonHasConnected,
            onFailure: onFailure
        )
    }

    func stop() {
        isStopped = true
        monitors.forEach { $0.cancel() }
        monitors.removeAll()
        let running = children.reversed().filter(\.isRunning)
        for child in running {
            child.terminate()
        }
        for child in running {
            child.waitUntilExit()
        }
        children.removeAll()
    }

    private func launch(
        _ name: String,
        candidates: [URL],
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL? = nil,
        port: UInt16,
        startupTimeout: Int = 15,
        daemonHasConnected: (() -> Bool)? = nil,
        onFailure: @escaping (String, String) -> Void
    ) {
        let title = "\(name) failed to start"
        func fail(_ detail: String, title: String = title) {
            record(detail)
            logger.error("\(detail, privacy: .public)")
            onFailure(title, detail)
        }

        guard let executable = candidates.first(where: {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }) else {
            let paths = candidates.map(\.path).joined(separator: ", ")
            fail("Could not find an executable for \(name). Checked: \(paths)")
            return
        }

        let child = Process()
        child.executableURL = executable
        child.arguments = arguments
        child.environment = environment
        child.currentDirectoryURL = workingDirectory
        let serviceOutput = ServiceOutput()
        child.standardError = serviceOutput.pipe
        do {
            try child.run()
            output[name] = serviceOutput
            children.append(child)
            if port == 8178 { sttChild = child }
            record("Started \(name) (PID \(child.processIdentifier)) from \(executable.path)")
        } catch {
            fail("Could not start \(executable.path): \(error.localizedDescription)")
            return
        }

        let monitor = Task {
            let deadline = ContinuousClock.now + .seconds(startupTimeout)
            var ready = false
            while !Task.isCancelled {
                // VoiceStore owns daemon crash detection after the first successful API response.
                if daemonHasConnected?() == true {
                    record("\(name) API ready on port \(port)")
                    return
                }
                if !child.isRunning {
                    if Self.isIntentionalStop(child) {
                        if name != "tts-server" && port != 8178 { wasExternallyStopped = true }
                        record("\(name) stopped externally (status \(child.terminationStatus)); not reporting as a crash")
                        return
                    }
                    let reason = child.terminationReason == .exit ? "exit status" : "signal"
                    let failureTitle = ready ? "\(name) stopped unexpectedly" : title
                    fail("\(name) stopped with \(reason) \(child.terminationStatus). Arguments: \(arguments.joined(separator: " "))",
                         title: failureTitle)
                    return
                }
                if daemonHasConnected == nil, !ready, isListening(port: port) {
                    ready = true
                    record("\(name) listening on port \(port)")
                }
                if !ready, ContinuousClock.now >= deadline {
                    fail("\(name) did not become ready on port \(port) within \(startupTimeout) seconds. Arguments: \(arguments.joined(separator: " "))")
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        if port == 8178 { sttMonitor = monitor }
        monitors.append(monitor)
    }

    private static func isIntentionalStop(_ child: Process) -> Bool {
        switch child.terminationReason {
        case .exit:
            return child.terminationStatus == 0
        case .uncaughtSignal:
            return [SIGINT, SIGTERM, SIGKILL].contains(child.terminationStatus)
        @unknown default:
            return false
        }
    }

    private func record(_ event: String) {
        events.append(event)
        if events.count > 20 { events.removeFirst() }
    }

    private func isListening(port: UInt16) -> Bool {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return false }
        defer { close(socket) }
        guard fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else { return false }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var descriptor = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, 100) > 0 else { return false }
        var connectionError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(socket, SOL_SOCKET, SO_ERROR, &connectionError, &length) == 0
            && connectionError == 0
    }
}
