//
//  RecordingIndicatorWindow.swift
//  Parrot
//
//  Floating window that displays recording indicator with animated waveform
//

import Cocoa
import SwiftUI
import Combine

class RecordingIndicatorWindow: FloatingPanelWindow {
    private let audioManager: AudioManager
    private var controlSubscription: AnyCancellable?
    weak var appDelegate: AppDelegate?

    init(audioManager: AudioManager, appDelegate: AppDelegate? = nil) {
        self.audioManager = audioManager
        self.appDelegate = appDelegate
        super.init(size: PanelMetrics.windowSize(for: PanelMetrics.recordingBody(controls: audioManager.showRecordingControls)),
                   positionKey: "recordingPanelCenter", anchor: .top)
        setAccessibilityTitle("Parrot Recording")
        controlSubscription = audioManager.$showRecordingControls.removeDuplicates().sink { [weak self] enabled in
            // Published emits before the value changes; lay out after SwiftUI can read it.
            DispatchQueue.main.async { self?.resizePanel(to: PanelMetrics.windowSize(for: PanelMetrics.recordingBody(controls: enabled))) }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        settings.target = self; menu.addItem(settings)
        let reset = NSMenuItem(title: "Reset Position", action: #selector(resetFromMenu), keyEquivalent: "")
        reset.target = self; menu.addItem(reset)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Parrot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp; menu.addItem(quit)
        NSMenu.popUpContextMenu(menu, with: event, for: contentView!)
    }
    @objc private func openSettingsFromMenu() { appDelegate?.openSettings() }
    @objc private func resetFromMenu() { resetPosition() }

    func show() {
        if contentView == nil || !(contentView is PanelHostingView<RecordingIndicatorView>) {
            installContent(RecordingIndicatorView(audioManager: audioManager))
        }
        showPanel()
    }
    func hide() { hidePanel(releaseContent: true) }
}

struct RecordingIndicatorView: View {
    @ObservedObject var audioManager: AudioManager
    var preview = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let ink = Color(red: 1, green: 0.20, blue: 0.30)
    private let blue = Color(red: 0.10, green: 0.62, blue: 1)
    private var paused: Bool { !preview && audioManager.isRecordingPaused }
    private var preparing: Bool { !preview && audioManager.isPreparingToRecord }
    private var controls: Bool { audioManager.showRecordingControls }
    private var remaining: Double { max(0, audioManager.maxRecordingDuration - audioManager.recordingDuration) }
    private var countdown: Bool { !preview && remaining <= 10 }

    var body: some View {
        let size = PanelMetrics.recordingBody(controls: controls)
        let shape = RoundedRectangle(cornerRadius: audioManager.panelShape.cornerRadius, style: .continuous)
        let seconds = preview ? 12 : (countdown ? Int(ceil(remaining)) : Int(audioManager.recordingDuration))
        HStack(spacing: controls ? 15 : 12) {
            RecordingTrace(audio: audioManager, preview: preview, paused: paused, ink: ink, cursor: paused ? blue : ink)
                .frame(width: controls ? 106 : 64, height: controls ? 106 : 64)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text(preparing ? "Starting…" : paused ? "Paused" : "Recording")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 0)
                    PanelDragHandle().frame(width: 16, height: 22).allowsHitTesting(!preview)
                }
                Text((countdown ? "−" : "") + String(format: "%02d:%02d", seconds / 60, seconds % 60))
                    .font(.system(size: controls ? 31 : 26, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(countdown ? Color.orange : Color.white)
                    .contentTransition(reduceMotion ? .identity : .numericText(countsDown: countdown))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: seconds)
                    .accessibilityLabel(countdown ? "Time remaining" : "Elapsed time")
                    .accessibilityValue("\(seconds) seconds")
                if controls {
                    Spacer(minLength: 5)
                    HStack(spacing: 6) {
                        Button {
                            audioManager.toggleRecordingPause()
                        } label: {
                            ZStack {
                                Capsule().fill(.white.opacity(0.055))
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.07)))
                                if paused {
                                    Text("Resume").font(.system(size: 12, weight: .semibold))
                                } else {
                                    Image(systemName: "pause.fill").font(.system(size: 17, weight: .bold))
                                }
                            }
                            .foregroundStyle(ink)
                        }
                        .accessibilityLabel(paused ? "Resume recording" : "Pause recording")
                        .help(paused ? "Resume recording" : "Pause recording")
                        .disabled(preparing || preview)
                        Button {
                            audioManager.stopRecordingAndPlayback()
                        } label: {
                            ZStack {
                                Circle().fill(paused ? blue : Color.white.opacity(0.065))
                                Image(systemName: paused ? "checkmark" : "stop.fill")
                                    .font(.system(size: paused ? 15 : 10, weight: .bold))
                            }
                            .frame(width: paused ? 34 : 28, height: paused ? 34 : 28)
                        }
                        .accessibilityLabel("Stop recording and listen")
                        .help("Stop recording and listen")
                        .disabled(preview)
                    }
                    .buttonStyle(.plain)
                    .frame(height: 34)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, controls ? 15 : 12)
        .frame(width: size.width, height: size.height)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .background(LinearGradient(colors: [Color(white: 0.105), Color(white: 0.055)], startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
        .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.32), radius: 5, y: 2)
        .padding(PanelMetrics.inset)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: paused)
    }
}

private struct RecordingTrace: View {
    @ObservedObject var audio: AudioManager
    let preview: Bool
    let paused: Bool
    let ink: Color
    let cursor: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var samples: [Double] = []
    @State private var lastSample = Date.distantPast
    private static let example = [0.68, 0.32, 0.26, 0.37, 0.14, 0.6, 0.81, 0.11, 0.04, 0.07, 0.14, 0.1, 0.34, 0.76, 0.44, 0.17, 0.28, 0.58]

    var body: some View {
        let well = RoundedRectangle(cornerRadius: 12, style: .continuous)
        ZStack {
            well.fill(Color(white: 0.025))
                .overlay(well.strokeBorder(.white.opacity(0.045)))
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: preview || paused || reduceMotion)) { time in
                Canvas { context, size in
                    let levels = preview ? Self.example : samples
                    let phase = (paused || preview || reduceMotion) ? 0 : min(1, max(0, time.date.timeIntervalSince(lastSample) / 0.05))
                    var trace = Path()
                    for (index, sample) in levels.reversed().enumerated() {
                        let x = size.width / 2 - 1 - (CGFloat(index) + phase) * 3
                        guard x > 1 else { break }
                        let height = max(1, min(1, sample) * (size.height - 10))
                        trace.move(to: CGPoint(x: x, y: (size.height - height) / 2))
                        trace.addLine(to: CGPoint(x: x, y: (size.height + height) / 2))
                    }
                    context.stroke(trace, with: .color(ink), lineWidth: 1.2)
                }
            }
            GeometryReader { proxy in
                let height = proxy.size.height
                Path { path in
                    path.move(to: CGPoint(x: proxy.size.width / 2, y: 0))
                    path.addLine(to: CGPoint(x: proxy.size.width / 2, y: height))
                }.stroke(cursor, lineWidth: 1)
                ForEach([CGFloat.zero, height], id: \.self) { y in
                    Circle().fill(cursor).frame(width: 5, height: 5)
                        .position(x: proxy.size.width / 2, y: y)
                }
            }
            .shadow(color: cursor.opacity(0.32), radius: 4)
        }
        .accessibilityHidden(true)
        .onReceive(audio.$recordingLevel) { level in
            guard !preview, audio.isRecording, !audio.isRecordingPaused, !audio.isPreparingToRecord else { return }
            if samples.count == 24 { samples.removeFirst() }
            samples.append(level)
            lastSample = Date()
        }
        .onChange(of: audio.isRecording) { _, active in
            if !active { samples.removeAll() }
        }
    }
}
