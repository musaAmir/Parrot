import AppKit
import SwiftUI
import Combine

enum PanelMetrics {
    static let inset: CGFloat = 8
    static let playbackBody = CGSize(width: 296, height: 136)
    static let waveformSize: CGFloat = 106
    static let controlHeight: CGFloat = 34
    static func recordingBody(controls: Bool) -> CGSize {
        controls ? CGSize(width: 296, height: 136) : CGSize(width: 232, height: 92)
    }
    static func windowSize(for body: CGSize) -> CGSize {
        CGSize(width: body.width + inset * 2, height: body.height + inset * 2)
    }
}

/// Shared placement and dragging behavior for both floating panels.
class FloatingPanelWindow: NSPanel {
    private let positionKey: String
    private let anchor: PanelPlacement.Anchor
    private var subscriptions = Set<AnyCancellable>()
    private var placing = false
    private var visibilityGeneration = UUID()

    init(size: CGSize, positionKey: String, anchor: PanelPlacement.Anchor) {
        self.positionKey = positionKey
        self.anchor = anchor
        super.init(contentRect: CGRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = true
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        NotificationCenter.default.publisher(for: NSWindow.didMoveNotification, object: self)
            .sink { [weak self] _ in self?.saveCenter() }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.restorePosition() }.store(in: &subscriptions)
        restorePosition()
        orderOut(nil)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private var savedCenter: CGPoint? {
        guard let values = UserDefaults.standard.array(forKey: positionKey) as? [Double],
              values.count == 2, values.allSatisfy(\.isFinite) else { return nil }
        return CGPoint(x: values[0], y: values[1])
    }

    private func targetScreen(for point: CGPoint?) -> NSScreen? {
        let screens = NSScreen.screens
        if let point, let screen = screens.first(where: { $0.visibleFrame.contains(point) }) { return screen }
        return screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main ?? screens.first
    }

    private func restorePosition() {
        let center = savedCenter
        let screen = targetScreen(for: center)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let usableCenter = center.flatMap { screen.contains($0) ? $0 : nil }
        place(PanelPlacement.frame(size: frame.size, screen: screen, anchor: anchor, savedCenter: usableCenter))
    }

    private func place(_ rect: CGRect) {
        placing = true
        setFrame(rect, display: true)
        placing = false
    }

    private func saveCenter() {
        guard !placing else { return }
        UserDefaults.standard.set([Double(frame.midX), Double(frame.midY)], forKey: positionKey)
    }

    func installContent<Content: View>(_ rootView: Content) {
        let hosting = PanelHostingView(rootView: rootView)
        // Window geometry belongs to the panel; SwiftUI must not resize it first.
        hosting.sizingOptions = []
        contentView = hosting
    }

    func resizePanel(to size: CGSize) {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let screen = targetScreen(for: center)?.visibleFrame ?? frame
        place(PanelPlacement.resized(frame, to: size, screen: screen))
    }

    func finishDragging() {
        resizePanel(to: frame.size)
        saveCenter()
    }

    func resetPosition() {
        UserDefaults.standard.removeObject(forKey: positionKey)
        restorePosition()
    }

    func showPanel() {
        visibilityGeneration = UUID()
        restorePosition()
        alphaValue = 1
        orderFrontRegardless()
    }

    func hidePanel(releaseContent: Bool = false) {
        visibilityGeneration = UUID()
        let generation = visibilityGeneration
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.visibilityGeneration == generation else { return }
            self.orderOut(nil)
            if releaseContent { self.contentView = nil }
        })
    }
}

/// Tracks native mouse events without requiring this non-activating panel to become key.
private final class PanelWindowDrag {
    private weak var window: NSWindow?
    private var start: CGPoint = .zero
    private var origin: CGPoint = .zero
    func begin(_ event: NSEvent, window: NSWindow?) {
        self.window = window
        guard let window else { return }
        start = window.convertPoint(toScreen: event.locationInWindow)
        origin = window.frame.origin
    }
    func move(_ event: NSEvent) {
        guard let window else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        window.setFrameOrigin(CGPoint(x: origin.x + point.x - start.x, y: origin.y + point.y - start.y))
    }
    func end() { (window as? FloatingPanelWindow)?.finishDragging(); window = nil }
}

final class PanelHostingView<Content: View>: NSHostingView<Content> {
    private let panelDrag = PanelWindowDrag()
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { panelDrag.begin(event, window: window) }
    override func mouseDragged(with event: NSEvent) { panelDrag.move(event) }
    override func mouseUp(with event: NSEvent) { panelDrag.end() }
}

/// Explicit native drag target so SwiftUI controls do not swallow panel movement.
struct PanelDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragTargetView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
    private final class DragTargetView: NSView {
        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(true)
            setAccessibilityLabel("Drag panel to move")
            toolTip = "Drag to move the panel"
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        private let panelDrag = PanelWindowDrag()
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { panelDrag.begin(event, window: window) }
        override func mouseDragged(with event: NSEvent) { panelDrag.move(event) }
        override func mouseUp(with event: NSEvent) { panelDrag.end() }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.tertiaryLabelColor.setFill()
            for x in [bounds.midX - 3, bounds.midX + 3] {
                for y in [bounds.midY - 6, bounds.midY, bounds.midY + 6] {
                    NSBezierPath(ovalIn: CGRect(x: x - 1.2, y: y - 1.2, width: 2.4, height: 2.4)).fill()
                }
            }
        }
    }
}

struct PanelChrome: ViewModifier {
    let shape: PanelShape

    func body(content: Content) -> some View {
        let outline = RoundedRectangle(cornerRadius: shape.cornerRadius, style: .continuous)
        content
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            .background(
                LinearGradient(colors: [Color(white: 0.105), Color(white: 0.055)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: outline
            )
            .overlay(outline.strokeBorder(.white.opacity(0.14), lineWidth: 1).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.32), radius: 5, y: 2)
            .padding(PanelMetrics.inset)
    }
}

struct WaveformWell: View {
    var body: some View {
        let outline = RoundedRectangle(cornerRadius: 12, style: .continuous)
        outline.fill(Color(white: 0.025))
            .overlay(outline.strokeBorder(.white.opacity(0.045)))
    }
}

struct WaveformPlayhead: View {
    let color: Color

    var body: some View {
        ZStack {
            Rectangle().fill(color).frame(width: 1)
            VStack(spacing: 0) {
                Circle().fill(color).frame(width: 5, height: 5)
                Spacer(minLength: 0)
                Circle().fill(color).frame(width: 5, height: 5)
            }
            .padding(.vertical, -2.5)
        }
        .frame(width: 5)
        .shadow(color: color.opacity(0.32), radius: 4)
    }
}

enum AudioPanelAction {
    case pause, resume, play, replay, stopAndListen, finishAndListen, cancel, closePlayback, stopPlayback

    var title: String {
        switch self {
        case .pause: return "Pause"
        case .resume: return "Resume"
        case .play: return "Play"
        case .replay: return "Replay"
        case .stopAndListen, .finishAndListen: return "Stop & Listen"
        case .cancel: return "Cancel"
        case .closePlayback: return "Close and Stop Playback"
        case .stopPlayback: return "Stop Playback"
        }
    }

    var symbol: String {
        switch self {
        case .pause: return "pause.fill"
        case .resume, .play: return "play.fill"
        case .replay: return "arrow.counterclockwise"
        case .stopAndListen, .stopPlayback: return "stop.fill"
        case .finishAndListen: return "checkmark"
        case .cancel, .closePlayback: return "xmark"
        }
    }
}

struct AudioPanelButton: View {
    let control: AudioPanelAction
    var primary = false
    var showsTitle = false
    var tint: Color = .white
    var fill: Color = .white.opacity(0.065)
    var preview = false
    var action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        if preview {
            face(hovered: false, pressed: false)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        } else {
            Button(action: action) {
                face(hovered: hovering, pressed: false)
            }
            .buttonStyle(PressStyle(face: { pressed in face(hovered: hovering, pressed: pressed) }))
            .onHover { hovering = $0 }
            .accessibilityLabel(control.title)
            .help(control.title)
            .opacity(enabled ? 1 : 0.4)
        }
    }

    private func face(hovered: Bool, pressed: Bool) -> some View {
        ZStack {
            Capsule()
                .fill(fill)
                .overlay {
                    Capsule().fill(.white.opacity(pressed ? 0.16 : hovered ? 0.09 : 0))
                }
                .overlay {
                    Capsule().strokeBorder(.white.opacity(primary ? 0.07 : 0), lineWidth: 1)
                }
            if showsTitle {
                Text(control.title).font(.system(size: 12, weight: .semibold))
            } else {
                Image(systemName: control.symbol)
                    .font(.system(size: primary ? 16 : 12, weight: .semibold))
            }
        }
        .foregroundStyle(tint)
        .frame(width: primary ? nil : PanelMetrics.controlHeight, height: PanelMetrics.controlHeight)
        .frame(maxWidth: primary ? .infinity : PanelMetrics.controlHeight)
        .contentShape(Capsule())
        .scaleEffect(pressed && !reduceMotion ? 0.96 : 1)
    }

    private struct PressStyle<Face: View>: ButtonStyle {
        let face: (Bool) -> Face

        func makeBody(configuration: Configuration) -> some View {
            face(configuration.isPressed)
        }
    }
}
