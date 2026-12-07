import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import IOKit.hid
import OSLog

private enum FnEventSource: String {
    case hid, tap, local
}

private struct DoubleFnGesture {
    private struct Edge {
        let time: TimeInterval
        var sources: Set<FnEventSource>
    }

    var isDown: Bool
    private(set) var lastPress: TimeInterval?
    private var lastDown: Edge?
    private var lastUp: Edge?

    mutating func cancel() {
        lastPress = nil
    }

    mutating func receive(down: Bool, source: FnEventSource, time: TimeInterval, modified: Bool) -> Bool {
        if modified { cancel() }
        let edgePath = down ? \Self.lastDown : \Self.lastUp

        // A delayed copy can arrive after the opposite edge has already been accepted.
        if let previous = self[keyPath: edgePath], time - previous.time < 0.040 {
            if !previous.sources.contains(source) {
                self[keyPath: edgePath]?.sources.insert(source)
                return false
            }
        }
        guard down != isDown else { return false }

        isDown = down
        self[keyPath: edgePath] = Edge(time: time, sources: [source])
        guard down, !modified else { return false }
        if let lastPress {
            let elapsed = time - lastPress
            if elapsed < 0.050 { return false }
            if elapsed <= 0.450 {
                cancel()
                return true
            }
        }
        lastPress = time
        return false
    }
}

@MainActor
final class DoubleFnMonitor {
    private static let requestKey = "T3VoiceRequestedInputMonitoring"
    private static let otherModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
    // Apple Vendor Top Case usages aren't exported by the public HID usage tables.
    private static let topCasePage = 0x00FF
    private static let keyboardFnUsage = 0x0003
    private static let logURL = URL(fileURLWithPath: "/tmp/t3-voice-fn.log")
    private static let logger = Logger(subsystem: "dev.msv.t3-voice", category: "DoubleFn")

    private let store: VoiceStore
    private var localMonitor: Any?
    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var hidManager: IOHIDManager?
    private var permissionTask: Task<Void, Never>?
    private var gesture = DoubleFnGesture(isDown: false)
    private var logLines: [String] = []
    private var lastStatus: [String: String] = [:]

    init(store: VoiceStore) {
        self.store = store
    }

    func start() {
        gesture = DoubleFnGesture(isDown: NSEvent.modifierFlags.contains(.function))
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                if event.type == .flagsChanged {
                    self?.handleFlags(
                        keyCode: Int(event.keyCode),
                        flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)),
                        source: .local
                    )
                } else {
                    self?.handleKeyDown(keyCode: Int(event.keyCode), isRepeat: event.isARepeat)
                }
            }
            return event
        }

        refreshPermissions()
        if !store.inputMonitoringAllowed, !UserDefaults.standard.bool(forKey: Self.requestKey) {
            UserDefaults.standard.set(true, forKey: Self.requestKey)
            _ = CGRequestListenEventAccess()
            refreshPermissions()
        }
        installMissingListeners()
        if eventTap == nil || hidManager == nil { retryListeners() }
    }

    private func refreshPermissions() {
        store.inputMonitoringAllowed = CGPreflightListenEventAccess()
        store.accessibilityGranted = AXIsProcessTrusted()
        logStatus("CGPreflightListenEventAccess()", "\(store.inputMonitoringAllowed)")
        logStatus("AXIsProcessTrusted()", "\(store.accessibilityGranted)")
    }

    private func installMissingListeners() {
        if hidManager == nil { installHIDManager() }
        if eventTap == nil {
            installEventTap(at: .cghidEventTap, name: ".cghidEventTap")
            if eventTap == nil {
                installEventTap(at: .cgSessionEventTap, name: ".cgSessionEventTap")
            } else {
                logStatus("CGEventTap .cgSessionEventTap", "skipped")
            }
        }
        store.inputMonitoringGranted = eventTap != nil || hidManager != nil
    }

    private func retryListeners() {
        guard permissionTask == nil else { return }
        permissionTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                refreshPermissions()
                installMissingListeners()
                if eventTap != nil && hidManager != nil {
                    permissionTask = nil
                    return
                }
            }
        }
    }

    func stop() {
        permissionTask?.cancel()
        permissionTask = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        removeEventTap()
        if let hidManager, let runLoop = CFRunLoopGetMain() {
            IOHIDManagerUnscheduleFromRunLoop(hidManager, runLoop, CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        hidManager = nil
        store.inputMonitoringGranted = false
    }

    private func installHIDManager() {
        guard let runLoop = CFRunLoopGetMain() else {
            logStatus("IOHIDManagerOpen", "skipped: main run loop unavailable")
            return
        }
        let options = IOOptionBits(kIOHIDOptionsTypeNone)
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, options)
        let devices = [
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard],
            [kIOHIDDeviceUsagePageKey: Self.topCasePage],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, devices as CFArray)
        IOHIDManagerSetInputValueMatching(manager, [
            kIOHIDElementUsagePageKey: Self.topCasePage,
            kIOHIDElementUsageKey: Self.keyboardFnUsage,
        ] as CFDictionary)
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, _, value in
            guard result == kIOReturnSuccess, let context else { return }
            let monitor = Unmanaged<DoubleFnMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                monitor.handleHIDValue(value)
            }
        }, Unmanaged.passUnretained(self).toOpaque())

        let mode = CFRunLoopMode.commonModes.rawValue
        IOHIDManagerScheduleWithRunLoop(manager, runLoop, mode)
        let result = IOHIDManagerOpen(manager, options)
        let resultHex = String(UInt32(bitPattern: result), radix: 16)
        if result == kIOReturnSuccess {
            hidManager = manager
            logStatus("IOHIDManagerOpen", "success IOReturn=0 (0x0)")
        } else {
            IOHIDManagerUnscheduleFromRunLoop(manager, runLoop, mode)
            IOHIDManagerClose(manager, options)
            logStatus("IOHIDManagerOpen", "failed IOReturn=\(result) (0x\(resultHex))")
        }
    }

    private func removeEventTap() {
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let eventTap { CFMachPortInvalidate(eventTap) }
        tapSource = nil
        eventTap = nil
        store.inputMonitoringGranted = hidManager != nil
    }

    private func installEventTap(at location: CGEventTapLocation, name: String) {
        let status = "CGEventTap \(name)"
        guard let tap = CGEvent.tapCreate(
            tap: location,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue),
            callback: { _, type, event, context in
                if let context {
                    let monitor = Unmanaged<DoubleFnMonitor>.fromOpaque(context).takeUnretainedValue()
                    MainActor.assumeIsolated {
                        monitor.handleTapEvent(type, event: event)
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            logStatus(status, "creation failed tapIsEnabled=false")
            return
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            logStatus(status, "run-loop source creation failed tapIsEnabled=\(CGEvent.tapIsEnabled(tap: tap))")
            CFMachPortInvalidate(tap)
            return
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        let enabled = CGEvent.tapIsEnabled(tap: tap)
        logStatus(status, "created tapIsEnabled=\(enabled)")
        guard enabled else {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(tap)
            return
        }
        eventTap = tap
        tapSource = source
    }

    private func handleTapEvent(_ type: CGEventType, event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            guard let eventTap else { return }
            CGEvent.tapEnable(tap: eventTap, enable: true)
            let enabled = CGEvent.tapIsEnabled(tap: eventTap)
            log("CGEventTap re-enabled after type=\(type.rawValue) tapIsEnabled=\(enabled)")
            if hidManager == nil {
                gesture = DoubleFnGesture(isDown: NSEvent.modifierFlags.contains(.function))
            }
            if !enabled {
                removeEventTap()
                retryListeners()
            }
        case .flagsChanged:
            handleFlags(
                keyCode: Int(event.getIntegerValueField(.keyboardEventKeycode)),
                flags: event.flags,
                source: .tap
            )
        case .keyDown:
            handleKeyDown(
                keyCode: Int(event.getIntegerValueField(.keyboardEventKeycode)),
                isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            )
        default:
            break
        }
    }

    private func handleKeyDown(keyCode: Int, isRepeat: Bool) {
        if keyCode == kVK_Escape, !isRepeat, store.isSpeaking {
            store.stopSpeaking()
        }
    }

    private func handleHIDValue(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(element) == Self.topCasePage,
              IOHIDElementGetUsage(element) == Self.keyboardFnUsage else { return }
        let pressed = IOHIDValueGetIntegerValue(value)
        guard pressed == 1 || pressed == 0 else { return }
        handleFn(down: pressed == 1, flags: CGEventSource.flagsState(.combinedSessionState), source: .hid)
    }

    private func handleFlags(keyCode: Int, flags: CGEventFlags, source: FnEventSource) {
        guard keyCode == kVK_Function else {
            if !flags.isDisjoint(with: Self.otherModifiers) { gesture.cancel() }
            return
        }
        handleFn(down: flags.contains(.maskSecondaryFn), flags: flags, source: source)
    }

    private func handleFn(down: Bool, flags: CGEventFlags, source: FnEventSource) {
        let time = ProcessInfo.processInfo.systemUptime
        let delta = gesture.lastPress.map { String(format: "%.1fms", (time - $0) * 1_000) } ?? "-"
        let fired = gesture.receive(
            down: down,
            source: source,
            time: time,
            modified: !flags.isDisjoint(with: Self.otherModifiers)
        )
        log("Fn \(down ? "down" : "up") source=\(source.rawValue) flags=0x\(String(flags.rawValue, radix: 16)) delta=\(delta) fired=\(fired)")
        if fired {
            if store.isSpeaking {
                store.stopSpeaking()
            } else {
                store.toggleListening()
            }
        }
    }

    private func logStatus(_ name: String, _ value: String) {
        guard lastStatus[name] != value else { return }
        lastStatus[name] = value
        log("\(name)=\(value)")
    }

    private func log(_ line: String) {
        logLines.append(line)
        if logLines.count > 128 { logLines.removeFirst() }
        do {
            try (logLines.joined(separator: "\n") + "\n").write(to: Self.logURL, atomically: true, encoding: .utf8)
        } catch {
            Self.logger.error("Could not write Fn diagnostics: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Non-activating, draggable, resizable floating HUD panel showing the last 2–3 lines of live dictation.
/// Resizing scales the font size dynamically instead of adding more lines, and position/size persist across launches.
