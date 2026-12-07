import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

final class InputController: @unchecked Sendable {
    static let shared = InputController()

    private let lock = NSLock()
    private var virtualPos: CGPoint?
    private var lastMoveTime: CFAbsoluteTime = 0
    private var fracX: Double = 0
    private var fracY: Double = 0
    private var isLeftDown: Bool = false
    private var isRightDown: Bool = false
    private var lockedToTV: Bool = false

    private let eventSource = CGEventSource(stateID: .hidSystemState)

    var isLockedToTV: Bool {
        lock.lock()
        defer { lock.unlock() }
        return lockedToTV
    }

    func setLockedToTV(_ locked: Bool) {
        lock.lock()
        lockedToTV = locked
        lock.unlock()
        if locked {
            jumpToTV()
        }
    }

    static func isAccessibilityGranted() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibility() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: kCFBooleanTrue!] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func isNaturalScrollEnabled() -> Bool {
        if let val = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["com.apple.swipescrolldirection"] as? Bool {
            return val
        }
        return true
    }

    // MARK: - Pointer

    func moveBy(dxQuarterPx: Int16, dyQuarterPx: Int16) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        // Only re-sync from WindowServer if idle >150ms (prevents stale-position snapback jitter)
        if virtualPos == nil || (now - lastMoveTime) > 0.15 {
            virtualPos = CGEvent(source: nil)?.location
        }
        lastMoveTime = now

        fracX += Double(dxQuarterPx) / 4.0
        fracY += Double(dyQuarterPx) / 4.0
        let stepX = fracX.rounded(.towardZero)
        let stepY = fracY.rounded(.towardZero)
        fracX -= stepX
        fracY -= stepY
        let draggingLeft = isLeftDown
        let draggingRight = isRightDown
        let tvLock = lockedToTV

        guard let basePos = virtualPos else {
            lock.unlock()
            return
        }

        if stepX == 0 && stepY == 0 {
            lock.unlock()
            return
        }

        let rawTarget = CGPoint(x: basePos.x + stepX, y: basePos.y + stepY)
        let target = DisplayManager.shared.clamp(rawTarget, lockedToTV: tvLock)
        virtualPos = target
        lock.unlock()

        let eventType: CGEventType
        let button: CGMouseButton
        if draggingLeft {
            eventType = .leftMouseDragged
            button = .left
        } else if draggingRight {
            eventType = .rightMouseDragged
            button = .right
        } else {
            eventType = .mouseMoved
            button = .left
        }

        if let event = CGEvent(mouseEventSource: eventSource, mouseType: eventType, mouseCursorPosition: target, mouseButton: button) {
            event.setDoubleValueField(.mouseEventDeltaX, value: stepX)
            event.setDoubleValueField(.mouseEventDeltaY, value: stepY)
            event.post(tap: .cghidEventTap)
        }
    }

    func click(button: UInt8) {
        guard let pos = CGEvent(source: nil)?.location else { return }
        switch button {
        case 0: // Left click
            postMouse(.leftMouseDown, pos: pos, button: .left, clickCount: 1)
            postMouse(.leftMouseUp, pos: pos, button: .left, clickCount: 1)
        case 1: // Right click
            postMouse(.rightMouseDown, pos: pos, button: .right, clickCount: 1)
            postMouse(.rightMouseUp, pos: pos, button: .right, clickCount: 1)
        case 2: // Double left click
            postMouse(.leftMouseDown, pos: pos, button: .left, clickCount: 1)
            postMouse(.leftMouseUp, pos: pos, button: .left, clickCount: 1)
            postMouse(.leftMouseDown, pos: pos, button: .left, clickCount: 2)
            postMouse(.leftMouseUp, pos: pos, button: .left, clickCount: 2)
        default:
            break
        }
    }

    func buttonDown(button: UInt8) {
        guard let pos = CGEvent(source: nil)?.location else { return }
        lock.lock()
        if button == 0 { isLeftDown = true }
        if button == 1 { isRightDown = true }
        lock.unlock()

        if button == 0 {
            postMouse(.leftMouseDown, pos: pos, button: .left, clickCount: 1)
        } else if button == 1 {
            postMouse(.rightMouseDown, pos: pos, button: .right, clickCount: 1)
        }
    }

    func buttonUp(button: UInt8) {
        guard let pos = CGEvent(source: nil)?.location else { return }
        lock.lock()
        if button == 0 { isLeftDown = false }
        if button == 1 { isRightDown = false }
        lock.unlock()

        if button == 0 {
            postMouse(.leftMouseUp, pos: pos, button: .left, clickCount: 1)
        } else if button == 1 {
            postMouse(.rightMouseUp, pos: pos, button: .right, clickCount: 1)
        }
    }

    private func postMouse(_ type: CGEventType, pos: CGPoint, button: CGMouseButton, clickCount: Int64) {
        if let e = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: pos, mouseButton: button) {
            e.setIntegerValueField(.mouseEventClickState, value: clickCount)
            e.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Scroll

    func scroll(dx: Int16, dy: Int16) {
        if dx == 0 && dy == 0 { return }
        if let e = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(dy),
            wheel2: Int32(dx),
            wheel3: 0
        ) {
            e.post(tap: .cghidEventTap)
        }
    }

    // MARK: - 3-Finger Gestures (Spaces / Mission Control / App Exposé)

    func performGesture(_ gestureId: UInt8) {
        switch gestureId {
        case 1: // Space Left (Ctrl + Left Arrow)
            postKey(keyCode: 123, flags: .maskControl)
        case 2: // Space Right (Ctrl + Right Arrow)
            postKey(keyCode: 124, flags: .maskControl)
        case 3: // Mission Control (Ctrl + Up Arrow)
            postKey(keyCode: 126, flags: .maskControl)
        case 4: // App Exposé (Ctrl + Down Arrow)
            postKey(keyCode: 125, flags: .maskControl)
        default:
            break
        }
    }

    // MARK: - Media & TV Quick Controls

    func performMedia(_ mediaId: UInt8) {
        switch mediaId {
        case 1: // Play / Pause (NX_KEYTYPE_PLAY = 16)
            postSystemMediaKey(16)
        case 2: // Volume Up (NX_KEYTYPE_SOUND_UP = 0)
            postSystemMediaKey(0)
        case 3: // Volume Down (NX_KEYTYPE_SOUND_DOWN = 1)
            postSystemMediaKey(1)
        case 4: // Mute (NX_KEYTYPE_MUTE = 7)
            postSystemMediaKey(7)
        case 5: // Video Fullscreen ('f')
            postKey(keyCode: 3, flags: [])
        case 6: // Escape
            postKey(keyCode: 53, flags: [])
        case 7: // Space
            postKey(keyCode: 49, flags: [])
        case 8: // Left Arrow (seek back)
            postKey(keyCode: 123, flags: [])
        case 9: // Right Arrow (seek forward)
            postKey(keyCode: 124, flags: [])
        default:
            break
        }
    }

    private func postSystemMediaKey(_ keyType: Int32) {
        func send(down: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = Int((keyType << 16) | (down ? 0xA00 : 0xB00))
            if let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            )?.cgEvent {
                ev.post(tap: .cghidEventTap)
            }
        }
        send(down: true)
        send(down: false)
    }

    // MARK: - Keyboard

    func sendKey(keyCode: UInt8, modifiers: UInt8) {
        var flags: CGEventFlags = []
        if (modifiers & 1) != 0 { flags.insert(.maskShift) }
        if (modifiers & 2) != 0 { flags.insert(.maskControl) }
        if (modifiers & 4) != 0 { flags.insert(.maskAlternate) }
        if (modifiers & 8) != 0 { flags.insert(.maskCommand) }
        postKey(keyCode: CGKeyCode(keyCode), flags: flags)
    }

    func typeText(_ text: String) {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return }
        if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true),
           let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) {
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private func postKey(keyCode: CGKeyCode, flags: CGEventFlags) {
        if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Display Jumping

    func jumpToTV() {
        let info = DisplayManager.shared.currentInfo()
        guard let bounds = info.externalBounds else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        lock.lock()
        virtualPos = center
        lastMoveTime = CFAbsoluteTimeGetCurrent()
        lock.unlock()
        CGWarpMouseCursorPosition(center)
        if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: center, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
    }

    func jumpToBuiltIn() {
        let info = DisplayManager.shared.currentInfo()
        guard let bounds = info.builtInBounds else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        lock.lock()
        virtualPos = center
        lastMoveTime = CFAbsoluteTimeGetCurrent()
        lock.unlock()
        CGWarpMouseCursorPosition(center)
        if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: center, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
    }
}
