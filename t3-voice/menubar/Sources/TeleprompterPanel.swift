import AppKit
import SwiftUI

final class TeleprompterPanelController: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let store: VoiceStore
    private static let defaultSize = NSSize(width: 380, height: 92)
    private static let frameDefaultsKey = "T3VoiceTeleprompterFrame"

    var visibleFrame: NSRect? { panel.isVisible ? panel.frame : nil }

    init(store: VoiceStore) {
        self.store = store
        let defaultRect = NSRect(origin: .zero, size: Self.defaultSize)

        let panel = NSPanel(
            contentRect: defaultRect,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.minSize = NSSize(width: 260, height: 72)
        panel.maxSize = NSSize(width: 1000, height: 280)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: TeleprompterHUDView(store: store))
        self.panel = panel

        super.init()
        panel.delegate = self

        if let saved = UserDefaults.standard.string(forKey: Self.frameDefaultsKey) {
            let rect = NSRectFromString(saved)
            if rect.width >= 260, rect.height >= 72,
               NSScreen.screens.contains(where: { $0.visibleFrame.intersection(rect).width >= 80
                   && $0.visibleFrame.intersection(rect).height >= 40 }) {
                panel.setFrame(rect, display: false)
            } else {
                positionTopRight()
            }
        } else {
            positionTopRight()
        }

        store.onStateChange = { [weak self] in
            self?.syncVisibility()
        }
        syncVisibility()
    }

    func windowDidMove(_ notification: Notification) {
        saveFrame()
    }

    func windowDidResize(_ notification: Notification) {
        saveFrame()
    }

    private func saveFrame() {
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: Self.frameDefaultsKey)
        store.banner.reposition()
    }

    func syncVisibility() {
        let shouldShow = store.showTeleprompterHUD && store.state != .stopped
        if shouldShow {
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        } else if panel.isVisible {
            panel.orderOut(nil)
        }
        store.banner.reposition()
    }

    func resetFrame() {
        panel.setContentSize(Self.defaultSize)
        positionTopRight()
        saveFrame()
    }

    private func positionTopRight() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        let size = panel.frame.size
        let x = vf.maxX - size.width - 16
        let y = vf.maxY - size.height - 8
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

/// Native AppKit drag surface so dragging anywhere inside the borderless HUD smoothly moves the panel.
private final class DragNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

private struct WindowDragOverlay: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragNSView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct TeleprompterHUDView: View {
    let store: VoiceStore
    @State private var transcriptOverflows = false

    var body: some View {
        let snap = store.snapshot
        let text = snap?.transcriptBuffer.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lastLine = snap?.eventLog.last ?? ""

        GeometryReader { geo in
            let headerHeight: CGFloat = 18
            let verticalPadding: CGFloat = 18
            let viewportHeight = max(28, geo.size.height - headerHeight - verticalPadding - 6)
            // Keep ~2.5–3 lines visible regardless of panel height by scaling font size with height
            let dynamicFontSize = min(max(viewportHeight / 3.6, 11), 54)

            ZStack(alignment: .bottomTrailing) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        VoiceStatusPill(store: store)
                        if store.isSpeaking {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Speaking")
                        }
                        Spacer(minLength: 4)
                        if store.state == .muted {
                            Text("Say “\(snap?.triggerUnmute ?? "unmute")” to resume")
                                .lineLimit(1)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if let trigger = snap?.triggerSend {
                            Text("Say “\(trigger)” to send")
                                .lineLimit(1)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(height: headerHeight)

                    // Fixed 2–3 line viewport pinned to newest words; font scales as you resize the panel
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(
                                    text.isEmpty
                                        ? (lastLine.hasPrefix("✓") || lastLine.hasPrefix("✗") ? lastLine : (store.state == .muted ? "Dictation paused" : "Listening for speech…"))
                                        : text
                                )
                                .font(.system(size: dynamicFontSize, weight: .regular))
                                .foregroundStyle(
                                    text.isEmpty
                                        ? (lastLine.hasPrefix("✓") ? .green : lastLine.hasPrefix("✗") ? .red : .secondary)
                                        : .primary
                                )
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                Color.clear.frame(height: 1).id("hud-bottom")
                            }
                        }
                        .defaultScrollAnchor(.bottom, for: .sizeChanges)
                        .onScrollGeometryChange(for: Bool.self) { geometry in
                            geometry.contentSize.height > geometry.containerSize.height
                        } action: { _, overflows in
                            transcriptOverflows = overflows
                        }
                        .frame(height: viewportHeight)
                        .mask {
                            if transcriptOverflows {
                                LinearGradient(
                                    stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.18)],
                                    startPoint: .top, endPoint: .bottom
                                )
                            } else {
                                Color.white
                            }
                        }
                        .onAppear { proxy.scrollTo("hud-bottom", anchor: .bottom) }
                        .onChange(of: text) { _, _ in
                            proxy.scrollTo("hud-bottom", anchor: .bottom)
                        }
                        .onChange(of: geo.size.height) { _, _ in
                            proxy.scrollTo("hud-bottom", anchor: .bottom)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .allowsHitTesting(false)

                // Subtle corner resize grip cue
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.45))
                    .rotationEffect(.degrees(-45))
                    .padding(4)
                    .allowsHitTesting(false)

                // Inset 10px from edges so AppKit corner/edge resizing remains untouched
                WindowDragOverlay()
                    .padding(10)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .panelGlass(cornerRadius: 12)
        }
    }
}

struct VoiceStatusPill: View {
    let store: VoiceStore

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(store.state.tint)
                .frame(width: 5, height: 5)
                .accessibilityHidden(true)
            if store.state == .listening {
                AudioEqualizerView(level: store.inputLevel)
            }
            Text(store.state.label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(store.state.tint.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

struct AudioEqualizerView: View {
    let level: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let barScales = [0.55, 0.77, 1, 0.82, 0.59]

    var body: some View {
        let amplitude = min(max(level, 0), 1)
        HStack(spacing: 1.5) {
            ForEach(barScales.indices, id: \.self) { index in
                Capsule()
                    .fill(.green)
                    .frame(width: 2, height: 2 + 8 * amplitude * barScales[index])
            }
        }
        .frame(height: 10)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: amplitude)
        .accessibilityHidden(true)
    }
}

extension View {
    @ViewBuilder
    func panelGlass(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26, *) {
            glassEffect(.regular, in: shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.12), lineWidth: 1).allowsHitTesting(false) }
        } else {
            background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.12), lineWidth: 1).allowsHitTesting(false) }
        }
    }
}
