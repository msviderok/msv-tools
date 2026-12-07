import AppKit
import Foundation

@MainActor
final class MediaPlaybackCoordinator {
    enum LeaseReason: Hashable {
        case readAloud, dictation
    }

    private static let logURL = URL(fileURLWithPath: "/tmp/t3-voice-media.log")
    private var activeLeases: [LeaseReason: UUID] = [:]
    private var didPauseMedia = false
    private var pausedAppBundleID: String?
    private var operation: Task<Void, Never>?
    private var pendingResume: Task<Void, Never>?

    // Reserve the lease before starting work such as speech synthesis.
    func hold(_ reason: LeaseReason) {
        activeLeases[reason] = UUID()
        pendingResume?.cancel()
        pendingResume = nil
        log("acquire \(reason)")
    }

    func acquire(_ reason: LeaseReason, enabled: Bool) async {
        guard !Task.isCancelled else { return }
        if activeLeases[reason] == nil { hold(reason) }
        guard enabled, let lease = activeLeases[reason] else { return }
        let previous = operation
        let next = Task {
            await previous?.value
            guard activeLeases[reason] == lease, !didPauseMedia,
                  let status = await playbackStatus(), status.playing,
                  activeLeases[reason] == lease else { return }
            guard await Self.run(["pause"]) != nil else { return }
            didPauseMedia = true
            pausedAppBundleID = status.parentApplicationBundleIdentifier ?? status.bundleIdentifier
            log("paused \(reason) app=\(pausedAppBundleID ?? "unknown")")
        }
        operation = next
        await next.value
    }

    func release(_ reason: LeaseReason) {
        guard activeLeases.removeValue(forKey: reason) != nil else { return }
        log("release \(reason)")
        guard activeLeases.isEmpty else { return }
        let previous = operation
        let next = Task {
            // An in-flight pause may still set didPauseMedia after the last release.
            await previous?.value
            guard !Task.isCancelled, activeLeases.isEmpty, didPauseMedia else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, activeLeases.isEmpty else { return }
            // Once play is sent, let verification finish before another pause can run.
            pendingResume = nil
            await resume()
        }
        pendingResume = next
        operation = next
    }

    func releaseAll() {
        for reason in Array(activeLeases.keys) { release(reason) }
    }

    func waitForPlayback() async {
        await operation?.value
    }

    private func resume() async {
        log("play")
        _ = await Self.run(["play"])
        try? await Task.sleep(for: .milliseconds(300))
        var playing = await playbackIsPlaying()
        if playing == false, activeLeases.isEmpty {
            log("toggle-fallback")
            _ = await Self.run(["toggle-play-pause"])
            try? await Task.sleep(for: .milliseconds(250))
            playing = await playbackIsPlaying()
        }
        if playing != true, activeLeases.isEmpty {
            log("media-key-fallback \(playing == nil ? "no-status" : "paused")")
            postPlayPauseKey()
            try? await Task.sleep(for: .milliseconds(250))
            playing = await playbackIsPlaying()
        }
        if playing != true, activeLeases.isEmpty, let bundleID = pausedAppBundleID {
            log("app-wake-fallback \(bundleID)")
            let previousApp = NSWorkspace.shared.frontmostApplication
            if let targetApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                targetApp.activate()
                try? await Task.sleep(for: .milliseconds(180))
                _ = await Self.run(["play"])
                try? await Task.sleep(for: .milliseconds(220))
                playing = await playbackIsPlaying()
                if playing != true, activeLeases.isEmpty {
                    postPlayPauseKey()
                    try? await Task.sleep(for: .milliseconds(200))
                    playing = await playbackIsPlaying()
                }
                if let previousApp, previousApp.bundleIdentifier != bundleID {
                    previousApp.activate()
                }
            }
        }
        if playing == true {
            didPauseMedia = false
            pausedAppBundleID = nil
            log("resumed")
        } else if activeLeases.isEmpty {
            didPauseMedia = false
            pausedAppBundleID = nil
            log("resume-unconfirmed")
        }
    }

    private func playbackStatus() async -> PlaybackStatus? {
        guard let data = await Self.run(["get", "--no-artwork", "--allow-missing-title"]) else { return nil }
        return try? JSONDecoder().decode(PlaybackStatus.self, from: data)
    }

    private func playbackIsPlaying() async -> Bool? {
        await playbackStatus()?.playing
    }

    private func postPlayPauseKey() {
        let playKey = 16 // NX_KEYTYPE_PLAY
        for keyState in [0xa, 0xb] {
            NSEvent.otherEvent(with: .systemDefined, location: .zero,
                               modifierFlags: .init(rawValue: UInt(keyState << 8)),
                               timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                               data1: (playKey << 16) | (keyState << 8), data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }

    private func log(_ message: String) {
        let line = Data("\(Date().ISO8601Format(.iso8601(timeZone: .gmt).time(includingFractionalSeconds: true))) \(message)\n".utf8)
        guard let output = try? FileHandle(forWritingTo: Self.logURL) else {
            try? line.write(to: Self.logURL, options: .atomic)
            return
        }
        defer { try? output.close() }
        do {
            let size = try output.seekToEnd()
            if size + UInt64(line.count) > 16 * 1024 {
                try output.truncate(atOffset: 0)
                try output.seek(toOffset: 0)
            }
            try output.write(contentsOf: line)
        } catch { return }
    }

    private struct PlaybackStatus: Decodable {
        let playing: Bool
        let bundleIdentifier: String?
        let parentApplicationBundleIdentifier: String?
    }

    private nonisolated static func run(_ arguments: [String]) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runCommand(arguments))
            }
        }
    }

    private nonisolated static func runCommand(_ arguments: [String]) -> Data? {
        let searchPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = ["/opt/homebrew/bin", "/usr/local/bin"] + searchPath.split(separator: ":").map(String.init)
        let executable = directories.lazy
            .map { URL(fileURLWithPath: $0).appendingPathComponent("media-control") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard let executable else { return nil }

        // File-backed output lets the command exit even when its JSON exceeds a pipe's buffer.
        var template = FileManager.default.temporaryDirectory
            .appendingPathComponent("t3-voice-media.XXXXXX").path.utf8CString
        let descriptor = template.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let path = buffer.baseAddress else { return -1 }
            let descriptor = mkstemp(path)
            if descriptor >= 0 { _ = unlink(path) }
            return descriptor
        }
        guard descriptor >= 0 else { return nil }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let exited = DispatchSemaphore(value: 0)
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
            guard exited.wait(timeout: .now() + .seconds(2)) == .success else {
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                return nil
            }
            guard process.terminationStatus == 0 else { return nil }
            try output.seek(toOffset: 0)
            return try output.readToEnd() ?? Data()
        } catch {
            return nil
        }
    }
}
