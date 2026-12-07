import AppKit
import SwiftUI

private final class BannerHostingView: NSHostingView<FailureBannerView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct FailureBannerView: View {
    let kind: VoiceNotification.Kind
    let title: String
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: kind == .sentToT3 ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 23))
                .foregroundStyle(kind == .sentToT3 ? Color.green : Color.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .padding(3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .panelGlass(cornerRadius: 14)
    }
}

final class BannerPanelController {
    var hudFrame: (() -> NSRect?)?
    private let panel: NSPanel
    private var dismissal: Task<Void, Never>?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 358, height: 92),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    func show(kind: VoiceNotification.Kind, title: String, body: String) {
        dismissal?.cancel()
        panel.contentView = BannerHostingView(rootView: FailureBannerView(
            kind: kind, title: title, message: body, dismiss: { [weak self] in self?.dismiss() }
        ))
        position()
        panel.orderFrontRegardless()
        NSSound(named: kind == .sentToT3 ? "Glass" : "Basso")?.play()
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    func reposition() {
        if panel.isVisible { position() }
    }

    private func dismiss() {
        dismissal?.cancel()
        dismissal = nil
        panel.orderOut(nil)
    }

    private func position() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let bounds = screen.visibleFrame
        let size = panel.frame.size
        let origin = NSPoint(x: bounds.maxX - size.width - 16, y: bounds.maxY - size.height - 8)
        var frame = NSRect(origin: origin, size: size)
        if let hud = hudFrame?()?.insetBy(dx: -10, dy: -10), frame.intersects(hud) {
            let candidates = [
                NSPoint(x: origin.x, y: hud.minY - size.height),
                NSPoint(x: hud.minX - size.width, y: origin.y),
                NSPoint(x: origin.x, y: hud.maxY),
                NSPoint(x: hud.maxX, y: origin.y)
            ]
            for candidate in candidates {
                let alternative = NSRect(origin: candidate, size: size)
                if bounds.contains(alternative), !alternative.intersects(hud) {
                    frame = alternative
                    break
                }
            }
        }
        panel.setFrameOrigin(frame.origin)
    }
}
