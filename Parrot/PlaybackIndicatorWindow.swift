import Accelerate
import AppKit
import AVFoundation
import SwiftUI

class PlaybackIndicatorWindow: FloatingPanelWindow {
    var onInteraction: ((Bool) -> Void)?
    var onClose: (() -> Void)?
    private(set) var isScrubbing = false

    init(audioManager: AudioManager) {
        super.init(size: PanelMetrics.windowSize(for: PanelMetrics.playbackBody),
                   positionKey: "playbackPanelCenter", anchor: .bottom)
        setAccessibilityTitle("Parrot Playback")
        installContent(PlaybackIndicatorView(audioManager: audioManager,
            onInteraction: { [weak self] scrubbing in
                self?.isScrubbing = scrubbing
                self?.onInteraction?(scrubbing)
            }, onClose: { [weak self] in self?.onClose?() }))
    }

    func show() { showPanel() }

    func hide() {
        isScrubbing = false
        hidePanel()
    }
}

struct PlaybackIndicatorView: View {
    @ObservedObject var audioManager: AudioManager
    var preview = false
    var previewPaused = false
    var libraryWidth: CGFloat?
    var onInteraction: ((Bool) -> Void)?
    var onClose: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let blue = Color(red: 0.34, green: 0.72, blue: 1)
    private var playing: Bool { preview ? !previewPaused : audioManager.isPlaying && !audioManager.isPaused }
    private var progress: Double { preview ? 0.35 : audioManager.playbackProgress }
    private var duration: TimeInterval { preview ? 24 : audioManager.playbackDuration }
    private var seconds: Int { Int((progress * duration).rounded(.down)) }

    var body: some View {
        let bodyWidth = libraryWidth.map { $0 - 2 * PanelMetrics.inset } ?? PanelMetrics.playbackBody.width
        let waveformWidth = bodyWidth - 45 - 145
        HStack(spacing: 15) {
            PlaybackTrace(url: preview ? nil : audioManager.playbackURL, progress: progress,
                          duration: duration, preview: preview, playing: playing, accent: blue,
                          onSeek: audioManager.seek(to:), onInteraction: onInteraction,
                          peakCount: libraryWidth == nil ? 35 : 90)
                .frame(width: waveformWidth, height: PanelMetrics.waveformSize)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text(playing ? "Playback" : progress >= 1 ? "Finished" : "Paused")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 0)
                    if libraryWidth == nil {
                        PanelDragHandle().frame(width: 16, height: 22).allowsHitTesting(!preview)
                    }
                }
                .frame(height: 22)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Self.time(seconds))
                        .font(.system(size: 31, weight: .semibold))
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: seconds)
                    Text("/ " + Self.time(Int(duration)))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .monospacedDigit()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Playback time")
                .accessibilityValue("\(seconds) of \(Int(duration)) seconds")

                Spacer(minLength: 5)
                HStack(spacing: 6) {
                    AudioPanelButton(control: .replay, preview: preview) {
                        audioManager.replayRecording()
                        onInteraction?(false)
                    }
                    AudioPanelButton(control: playing ? .pause : .play, primary: true, tint: blue, preview: preview) {
                        audioManager.togglePlayback()
                        onInteraction?(false)
                    }
                    AudioPanelButton(control: libraryWidth == nil ? .closePlayback : .stopPlayback, preview: preview) {
                        onClose?()
                    }
                }
                .frame(height: PanelMetrics.controlHeight)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(15)
        .frame(width: bodyWidth, height: PanelMetrics.playbackBody.height)
        .modifier(PanelChrome(shape: audioManager.panelShape))
    }

    private static func time(_ seconds: Int) -> String {
        String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

private struct PlaybackTrace: View {
    let url: URL?
    let progress: Double
    let duration: TimeInterval
    let preview: Bool
    let playing: Bool
    let accent: Color
    let onSeek: (Double) -> Void
    let onInteraction: ((Bool) -> Void)?
    let peakCount: Int
    @State private var waveform: (url: URL, peaks: [Float])?
    @State private var scrubbing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let gutter: CGFloat = 6
    private static let example: [Float] = [
        0.31, 0.52, 0.70, 0.82, 0.58, 0.33, 0.45, 0.19, 0.24, 0.08, 0.06, 0.29,
        0.45, 0.62, 0.82, 0.68, 0.92, 0.41, 0.48, 0.13, 0.07, 0.32, 0.50, 0.71,
        0.91, 0.73, 0.52, 0.36, 0.22, 0.14, 0.28, 0.44, 0.29, 0.18, 0.08
    ]
    private var peaks: [Float] {
        if preview { return Self.example }
        return waveform?.url == url ? waveform?.peaks ?? [] : []
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width - 2 * Self.gutter
            let position = progress * width
            ZStack {
                WaveformWell()
                ZStack(alignment: .leading) {
                    bars(color: Color(red: 0.20, green: 0.32, blue: 0.42))
                    bars(color: accent)
                        .mask(alignment: .leading) { Rectangle().frame(width: position) }
                    WaveformPlayhead(color: accent)
                        .position(x: position, y: geometry.size.height / 2)
                }
                .padding(.horizontal, Self.gutter)
                .animation(playing && !scrubbing && !reduceMotion ? .linear(duration: 0.05) : nil,
                           value: progress)
            }
            .overlay {
                if !preview {
                    WaveformScrubber(gutter: Self.gutter, onSeek: onSeek) { active in
                        scrubbing = active
                        onInteraction?(active)
                    }
                    .accessibilityHidden(true)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityHidden(preview)
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(Int(progress * duration)) of \(Int(duration)) seconds")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(by: 5)
            case .decrement: step(by: -5)
            @unknown default: break
            }
        }
        .focusable(!preview)
        .onKeyPress(.leftArrow) { step(by: -5); return .handled }
        .onKeyPress(.rightArrow) { step(by: 5); return .handled }
        .help("Drag to scrub through the recording")
        .task(id: url) {
            guard let url else { waveform = nil; return }
            let reader = Task.detached(priority: .utility) { PlaybackWaveform.peaks(from: url, count: peakCount) }
            let peaks = await withTaskCancellationHandler {
                await reader.value
            } onCancel: {
                reader.cancel()
            }
            if !Task.isCancelled { waveform = (url, peaks) }
        }
    }

    private func step(by seconds: TimeInterval) {
        guard !preview, duration > 0 else { return }
        onSeek(min(1, max(0, progress + seconds / duration)))
        onInteraction?(false)
    }

    private func bars(color: Color) -> some View {
        Canvas { context, size in
            guard !peaks.isEmpty else { return }
            var path = Path()
            for (index, peak) in peaks.enumerated() {
                let x = (CGFloat(index) + 0.5) * size.width / CGFloat(peaks.count)
                let height = max(1, CGFloat(peak) * (size.height - 18))
                path.move(to: CGPoint(x: x, y: (size.height - height) / 2))
                path.addLine(to: CGPoint(x: x, y: (size.height + height) / 2))
            }
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
        }
    }
}

// Native mouse tracking also works when the waveform is inside the Settings scroll view.
private struct WaveformScrubber: NSViewRepresentable {
    let gutter: CGFloat
    let onSeek: (Double) -> Void
    let onInteraction: (Bool) -> Void

    func makeNSView(context: Context) -> Track { Track() }

    func updateNSView(_ view: Track, context: Context) {
        view.gutter = gutter
        view.onSeek = onSeek
        view.onInteraction = onInteraction
    }

    final class Track: NSView {
        var gutter: CGFloat = 0
        var onSeek: ((Double) -> Void)?
        var onInteraction: ((Bool) -> Void)?
        private var tracking = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

        override func mouseDown(with event: NSEvent) {
            tracking = true
            onInteraction?(true)
            seek(event)
        }

        override func mouseDragged(with event: NSEvent) { seek(event) }

        override func mouseUp(with event: NSEvent) {
            seek(event)
            tracking = false
            onInteraction?(false)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil && tracking {
                tracking = false
                let finish = onInteraction
                DispatchQueue.main.async { finish?(false) }
            }
        }

        private func seek(_ event: NSEvent) {
            let width = bounds.width - 2 * gutter
            guard width > 0 else { return }
            let x = convert(event.locationInWindow, from: nil).x
            onSeek?(min(1, max(0, (x - gutter) / width)))
        }
    }
}

private enum PlaybackWaveform {
    /// Read in bounded chunks and collect equally spaced peak levels without starting audio output.
    static func peaks(from url: URL, count requestedCount: Int) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { return [] }

        let length = file.length
        guard length > 0 else { return [] }
        let count = min(requestedCount, Int(length))
        var peaks = [Float](repeating: 0, count: count)
        do {
            for index in peaks.indices {
                let end = Int64(index + 1) * length / Int64(count)
                while file.framePosition < end {
                    if Task.isCancelled { return [] }
                    let frames = AVAudioFrameCount(min(Int64(buffer.frameCapacity), end - file.framePosition))
                    try file.read(into: buffer, frameCount: frames)
                    guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { return [] }
                    for channel in 0..<Int(buffer.format.channelCount) {
                        var peak: Float = 0
                        vDSP_maxmgv(channels[channel], 1, &peak, vDSP_Length(buffer.frameLength))
                        if peak.isFinite { peaks[index] = max(peaks[index], peak) }
                    }
                }
            }
        } catch {
            return []
        }
        let reference = max(0.025, peaks.max() ?? 0)
        return peaks.map { sqrt($0 / reference) }
    }
}
