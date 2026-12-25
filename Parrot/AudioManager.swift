//
//  AudioManager.swift
//  Parrot
//
//  Handles audio recording, playback, and user settings
//

import AVFoundation
import AppKit
import Combine
import CoreAudio

protocol RecordingSession: AnyObject {
    var delegate: AVAudioRecorderDelegate? { get set }
    var isMeteringEnabled: Bool { get set }
    var isRecording: Bool { get }
    var currentTime: TimeInterval { get }
    func record(forDuration duration: TimeInterval) -> Bool
    func pause()
    func stop()
    func updateMeters()
    func averagePower(forChannel channelNumber: Int) -> Float
}
extension AVAudioRecorder: RecordingSession {}

enum RecordingCue { case start, stop }

protocol RecordingFeedback: AnyObject {
    func play(_ cue: RecordingCue, completion: @escaping () -> Void)
    func cancel()
}

final class SystemRecordingFeedback: NSObject, RecordingFeedback, NSSoundDelegate {
    // Decode once, before a recording is requested. A short, muted wooden tap.
    private let startSound = NSSound(data: SystemRecordingFeedback.startCueData())
    private var activeSound: NSSound?
    private var completion: (() -> Void)?

    func play(_ cue: RecordingCue, completion: @escaping () -> Void) {
        cancel()
        let template = cue == .start ? startSound : NSSound(named: NSSound.Name("Bottle"))
        guard let sound = template?.copy() as? NSSound else {
            completion(); return
        }
        self.completion = completion
        activeSound = sound
        sound.delegate = self
        if !sound.play() { finish(sound) }
    }

    static func startCueData() -> Data {
        let sampleRate = 44100
        let frames = Int(Double(sampleRate) * 0.055)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8); append(UInt32(36 + frames * 2))
        data.append(contentsOf: "WAVEfmt ".utf8); append(UInt32(16))
        append(UInt16(1)); append(UInt16(1)); append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: "data".utf8); append(UInt32(frames * 2))
        var noiseState: UInt32 = 0x50415252
        var softenedNoise = 0.0
        for frame in 0..<frames {
            let t = Double(frame) / Double(sampleRate)
            let remaining = Double(frames - 1 - frame) / Double(sampleRate)
            let envelope = min(1, t / 0.0015) * exp(-t / 0.012) * min(1, remaining / 0.008)
            noiseState = noiseState &* 1664525 &+ 1013904223
            let noise = Double(noiseState) / Double(UInt32.max) * 2 - 1
            softenedNoise += 0.18 * (noise - softenedNoise)
            let tone = 0.75 * sin(2 * .pi * 480 * t)
                + 0.18 * sin(2 * .pi * 790 * t) + 0.07 * softenedNoise
            append(Int16((0.12 * envelope * tone * Double(Int16.max)).rounded()))
        }
        return data
    }

    func cancel() {
        let sound = activeSound
        activeSound = nil
        completion = nil
        sound?.delegate = nil
        sound?.stop()
    }

    func sound(_ sound: NSSound, didFinishPlaying flag: Bool) { finish(sound) }

    private func finish(_ sound: NSSound) {
        guard activeSound === sound else { return }
        let action = completion
        activeSound = nil
        completion = nil
        action?()
    }
}

class AudioManager: NSObject, ObservableObject, AVAudioPlayerDelegate, AVAudioRecorderDelegate {
    @Published private(set) var lastError: String?
    @Published var playbackDelay: Double = 0.5
    @Published var selectedInputDeviceUID: String?
    @Published var isRecording = false
    @Published private(set) var isPreparingToRecord = false
    @Published private(set) var isRecordingPaused = false
    @Published var showRecordingControls = true
    @Published var panelShape: PanelShape = .squared
    @Published var isPlaying = false
    @Published var isPaused = false
    @Published var hasSoundStarted = false
    @Published var playbackProgress: Double = 0.0
    @Published private(set) var playbackURL: URL?

    // Enable/disable flags for each mode
    @Published var holdModeEnabled: Bool = true
    @Published var toggleModeEnabled: Bool = false

    // Hold to record shortcut
    @Published var shortcutKeyCode: UInt16 = 6  // Z key
    @Published var shortcutModifierFlags: NSEvent.ModifierFlags = [.command, .shift]

    // Toggle to record shortcut
    @Published var toggleShortcutKeyCode: UInt16 = 17  // T key
    @Published var toggleShortcutModifierFlags: NSEvent.ModifierFlags = [.command, .shift]

    // Audio output settings
    @Published var playbackVolume: Double = 1.0 {
        didSet { audioPlayer?.volume = Float(playbackVolume) }
    }
    /// Slower playback makes it easier to hear how something was said. The pitch stays the same.
    @Published var playbackSpeed: Double = 1.0 {
        didSet { audioPlayer?.rate = Float(playbackSpeed) }
    }
    @Published var selectedOutputDeviceID: String?

    // App appearance
    @Published var showDockIcon: Bool = true
    @Published var showMenuBarIcon: Bool = true
    @Published var showPlaybackIndicator: Bool = true
    /// A brief cue plays after capture begins, without delaying or filtering audio.
    @Published var playStartSound: Bool = false
    /// Keep the existing preference key for stop sounds; upgrades start immediately.
    @Published var playFeedbackSounds: Bool = false
    @Published var overlayDismissDelay: Double = 5.0  // 1-20 seconds

    // Recording safety net: a stuck modifier key should not record forever.
    @Published var maxRecordingDuration: Double = 120.0  // 10-600 seconds
    /// Keep finished recordings on disk so they can be saved from the menu bar.
    @Published var keepRecordings: Bool = true

    /// Live microphone level, 0...1, updated while recording. Drives the waveform.
    @Published var recordingLevel: Double = 0.0
    /// Seconds elapsed in the current recording.
    @Published var recordingDuration: TimeInterval = 0

    private let feedbackSounds: RecordingFeedback
    private var audioRecorder: RecordingSession?
    private let makeRecorder: (URL, [String: Any]) throws -> RecordingSession
    private let makePlayer: (URL) throws -> AVAudioPlayer
    private var audioPlayer: AVAudioPlayer?
    private var recordedFileURL: URL?
    private var cancellables = Set<AnyCancellable>()
    private var isInitialLoad = true
    private var playbackTimer: Timer?
    private var recordingTimer: Timer?

    // System defaults to put back once we are done borrowing them
    private var previousDefaultInputUID: String?
    private var appliedInputUID: String?
    private let playbackScheduler = PlaybackScheduler()
    private let recordingDirectory: URL?
    /// Replaced in tests, which must not fill the Trash.
    var trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, recordingDirectory: URL? = nil, feedbackSounds: RecordingFeedback = SystemRecordingFeedback(), makeRecorder: @escaping (URL, [String: Any]) throws -> RecordingSession = { try AVAudioRecorder(url: $0, settings: $1) }, makePlayer: @escaping (URL) throws -> AVAudioPlayer = { try AVAudioPlayer(contentsOf: $0) }) {
        self.feedbackSounds = feedbackSounds
        self.defaults = defaults
        self.recordingDirectory = recordingDirectory
        self.makePlayer = makePlayer
        self.makeRecorder = makeRecorder
        super.init()
        loadSettings()
        DispatchQueue.main.async { [weak self] in
            self?.isInitialLoad = false
            self?.setupAutoSave()
        }
    }

    /// Persists settings shortly after any of them changes.
    ///
    /// This used to be four stacked `CombineLatest4`s - one of them padded with a
    /// duplicate publisher to reach arity 4, another firing on `$isRecording`.
    /// Merging the streams means adding a setting is a one-line change.
    private func setupAutoSave() {
        let settingsChanged: [AnyPublisher<Void, Never>] = [
            $playbackDelay.map { _ in }.eraseToAnyPublisher(),
            $holdModeEnabled.map { _ in }.eraseToAnyPublisher(),
            $toggleModeEnabled.map { _ in }.eraseToAnyPublisher(),
            $shortcutKeyCode.map { _ in }.eraseToAnyPublisher(),
            $shortcutModifierFlags.map { _ in }.eraseToAnyPublisher(),
            $toggleShortcutKeyCode.map { _ in }.eraseToAnyPublisher(),
            $toggleShortcutModifierFlags.map { _ in }.eraseToAnyPublisher(),
            $playbackVolume.map { _ in }.eraseToAnyPublisher(),
            $playbackSpeed.map { _ in }.eraseToAnyPublisher(),
            $selectedInputDeviceUID.map { _ in }.eraseToAnyPublisher(),
            $selectedOutputDeviceID.map { _ in }.eraseToAnyPublisher(),
            $showDockIcon.map { _ in }.eraseToAnyPublisher(),
            $showMenuBarIcon.map { _ in }.eraseToAnyPublisher(),
            $panelShape.map { _ in }.eraseToAnyPublisher(),
            $showRecordingControls.map { _ in }.eraseToAnyPublisher(),
            $showPlaybackIndicator.map { _ in }.eraseToAnyPublisher(),
            $playStartSound.map { _ in }.eraseToAnyPublisher(),
            $playFeedbackSounds.map { _ in }.eraseToAnyPublisher(),
            $overlayDismissDelay.map { _ in }.eraseToAnyPublisher(),
            $maxRecordingDuration.map { _ in }.eraseToAnyPublisher(),
            $keepRecordings.map { _ in }.eraseToAnyPublisher(),
        ]

        Publishers.MergeMany(settingsChanged)
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                guard let self = self, !self.isInitialLoad else { return }
                self.saveSettings()
            }
            .store(in: &cancellables)
    }

    func loadSettings() {
        // Check if this is first launch (no settings saved yet)
        let isFirstLaunch = defaults.value(forKey: "hasLaunchedBefore") == nil

        if let savedDelay = defaults.value(forKey: "playbackDelay") as? Double {
            playbackDelay = savedDelay
        }
        if let savedHoldEnabled = defaults.value(forKey: "holdModeEnabled") as? Bool {
            holdModeEnabled = savedHoldEnabled
        }
        if let savedToggleEnabled = defaults.value(forKey: "toggleModeEnabled") as? Bool {
            toggleModeEnabled = savedToggleEnabled
        }
        if let savedKeyCode = defaults.value(forKey: "shortcutKeyCode") as? UInt16 {
            shortcutKeyCode = savedKeyCode
        }
        if let savedModifiers = defaults.value(forKey: "shortcutModifierFlags") as? UInt {
            shortcutModifierFlags = NSEvent.ModifierFlags(rawValue: savedModifiers)
        }
        if let savedToggleKeyCode = defaults.value(forKey: "toggleShortcutKeyCode") as? UInt16 {
            toggleShortcutKeyCode = savedToggleKeyCode
        }
        if let savedToggleModifiers = defaults.value(forKey: "toggleShortcutModifierFlags") as? UInt {
            toggleShortcutModifierFlags = NSEvent.ModifierFlags(rawValue: savedToggleModifiers)
        }
        if let savedVolume = defaults.value(forKey: "playbackVolume") as? Double {
            playbackVolume = savedVolume
        }
        if let savedSpeed = defaults.value(forKey: "playbackSpeed") as? Double {
            playbackSpeed = savedSpeed
        }
        if let savedOutputDeviceID = defaults.string(forKey: "selectedOutputDeviceID") {
            selectedOutputDeviceID = savedOutputDeviceID
        }
        if let savedInputDeviceUID = defaults.string(forKey: "selectedInputDeviceUID") {
            selectedInputDeviceUID = savedInputDeviceUID
        }
        if let savedShowDockIcon = defaults.value(forKey: "showDockIcon") as? Bool {
            showDockIcon = savedShowDockIcon
        }
        if let savedShowMenuBarIcon = defaults.value(forKey: "showMenuBarIcon") as? Bool {
            showMenuBarIcon = savedShowMenuBarIcon
        }
        if let savedShowPlaybackIndicator = defaults.value(forKey: "showPlaybackIndicator") as? Bool {
            showPlaybackIndicator = savedShowPlaybackIndicator
        }
        if let savedPlayFeedback = defaults.value(forKey: "playFeedbackSounds") as? Bool {
            playFeedbackSounds = savedPlayFeedback
        }
        playStartSound = defaults.bool(forKey: "playStartSound")
        if let savedOverlayDelay = defaults.value(forKey: "overlayDismissDelay") as? Double {
            overlayDismissDelay = savedOverlayDelay
        }
        if let savedMaxDuration = defaults.value(forKey: "maxRecordingDuration") as? Double {
            maxRecordingDuration = savedMaxDuration
        }
        if let savedKeepRecordings = defaults.value(forKey: "keepRecordings") as? Bool {
            keepRecordings = savedKeepRecordings
        }

        playbackDelay = Self.clamped(playbackDelay, to: 0...5, fallback: 0.5)
        playbackVolume = Self.clamped(playbackVolume, to: 0...1, fallback: 1)
        playbackSpeed = Self.clamped(playbackSpeed, to: Self.playbackSpeeds, fallback: 1)
        maxRecordingDuration = Self.clamped(maxRecordingDuration, to: 10...600, fallback: 120)
        overlayDismissDelay = Self.clamped(overlayDismissDelay, to: 1...20, fallback: 5)

        if defaults.object(forKey: "showRecordingControls") != nil {
            showRecordingControls = defaults.bool(forKey: "showRecordingControls")
        }

        if let shape = defaults.string(forKey: "panelShape").flatMap(PanelShape.init(rawValue:)) { panelShape = shape }

        // Safety: On first launch, always show dock icon
        if isFirstLaunch {
            showDockIcon = true
            showMenuBarIcon = true
            defaults.set(true, forKey: "hasLaunchedBefore")
        }

        // Safety: Ensure at least one icon is always visible
        if !showDockIcon && !showMenuBarIcon {
            showDockIcon = true
        }
    }

    static let playbackSpeeds = 0.5...1.5

    private static func clamped(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }

    func saveSettings() {
        // Safety: Ensure at least one icon is always visible before saving
        if !showDockIcon && !showMenuBarIcon {
            showDockIcon = true
        }

        defaults.set(playbackDelay, forKey: "playbackDelay")
        defaults.set(holdModeEnabled, forKey: "holdModeEnabled")
        defaults.set(toggleModeEnabled, forKey: "toggleModeEnabled")
        defaults.set(shortcutKeyCode, forKey: "shortcutKeyCode")
        defaults.set(shortcutModifierFlags.rawValue, forKey: "shortcutModifierFlags")
        defaults.set(toggleShortcutKeyCode, forKey: "toggleShortcutKeyCode")
        defaults.set(toggleShortcutModifierFlags.rawValue, forKey: "toggleShortcutModifierFlags")
        defaults.set(playbackVolume, forKey: "playbackVolume")
        defaults.set(playbackSpeed, forKey: "playbackSpeed")
        defaults.setOrRemove(selectedOutputDeviceID, forKey: "selectedOutputDeviceID")
        defaults.setOrRemove(selectedInputDeviceUID, forKey: "selectedInputDeviceUID")
        defaults.set(showDockIcon, forKey: "showDockIcon")
        defaults.set(showMenuBarIcon, forKey: "showMenuBarIcon")
        defaults.set(panelShape.rawValue, forKey: "panelShape")
        defaults.set(showRecordingControls, forKey: "showRecordingControls")
        defaults.set(showPlaybackIndicator, forKey: "showPlaybackIndicator")
        defaults.set(playStartSound, forKey: "playStartSound")
        defaults.set(playFeedbackSounds, forKey: "playFeedbackSounds")
        defaults.set(overlayDismissDelay, forKey: "overlayDismissDelay")
        defaults.set(maxRecordingDuration, forKey: "maxRecordingDuration")
        defaults.set(keepRecordings, forKey: "keepRecordings")
    }

    // MARK: - Recording

    func startRecording() {
        guard !isRecording else { return }

        // Keep the previous take until capture begins: if the microphone refuses
        // to start, it is still the user's only recording.
        playbackScheduler.cancel()
        lastError = nil
        stopPlayback()
        recordingDuration = 0
        recordingLevel = 0
        isRecordingPaused = false
        isPreparingToRecord = true
        isRecording = true
        beginRecordingCapture()
    }

    private func beginRecordingCapture() {
        guard isRecording, isPreparingToRecord else { return }
        applyInputDevice()

        let url = RecordingStore.newRecordingURL(in: recordingDirectory ?? RecordingStore.directory)

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44100.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]

        do {
            let recorder = try makeRecorder(url, settings)
            recorder.isMeteringEnabled = true
            guard recorder.record(forDuration: maxRecordingDuration) else {
                Log.audio.error("AVAudioRecorder refused to start")
                lastError = "Recording couldn’t start. Check microphone access and the selected input device."
                try? FileManager.default.removeItem(at: url)
                cancelRecording()
                return
            }
            recorder.delegate = self

            audioRecorder = recorder
            replaceCurrentRecording(with: url)
            recordingDuration = 0
            recordingLevel = 0
            isPreparingToRecord = false
            startRecordingTimer()
            Log.audio.info("Recording started")
            if playStartSound { feedbackSounds.play(.start, completion: {}) }
        } catch {
            lastError = "Recording failed: \(error.localizedDescription)"
            try? FileManager.default.removeItem(at: url)
            Log.audio.error("Failed to start recording: \(error.localizedDescription)")
            cancelRecording()
        }
    }

    /// Paused takes remain active so shortcuts, sleep and Stop finish the same file.
    func toggleRecordingPause() {
        guard isRecording, let recorder = audioRecorder else { return }
        if isRecordingPaused {
            let remaining = maxRecordingDuration - recordingDuration
            guard remaining > 0 else { stopRecordingAndPlayback(); return }
            guard recorder.record(forDuration: remaining) else {
                lastError = "Recording couldn’t resume. Stop this take and check the microphone."
                return
            }
            isRecordingPaused = false
            startRecordingTimer()
        } else {
            // Already stopped, e.g. at the time limit with its callback still queued.
            // Resuming would call record() again and overwrite the finished file.
            guard recorder.isRecording else { return }
            recordingDuration = recorder.currentTime
            recorder.pause()
            stopRecordingTimer()
            isRecordingPaused = true
        }
    }

    func stopRecordingAndPlayback() {
        guard isRecording else { return }
        if isPreparingToRecord {
            cancelRecording()
            return
        }

        audioRecorder?.delegate = nil
        audioRecorder?.stop()
        audioRecorder = nil
        stopRecordingTimer()
        isRecordingPaused = false
        isRecording = false
        restoreDefaultDevices()
        Log.audio.info("Recording stopped after \(self.recordingDuration, format: .fixed(precision: 1))s")

        finishTakeAndSchedulePlayback()
    }

    /// Samples the microphone level so the indicator can show what is actually
    /// being picked up, rather than the canned sine wave it used to animate.
    private func startRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self = self, let recorder = self.audioRecorder, recorder.isRecording else { return }
            recorder.updateMeters()
            self.recordingLevel = Self.normalizedLevel(fromDecibels: recorder.averagePower(forChannel: 0))
            self.recordingDuration = recorder.currentTime
        }
    }

    private func stopRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingLevel = 0
    }

    /// Maps AVAudioRecorder's dBFS reading (roughly -160...0) onto 0...1.
    ///
    /// The floor is -50 dB rather than -160 because normal speech sits between
    /// about -30 and -5 dB; using the full range leaves the meter barely moving.
    static func normalizedLevel(fromDecibels decibels: Float) -> Double {
        let floor: Float = -50
        guard decibels.isFinite else { return 0 }
        let clamped = max(floor, min(0, decibels))
        return Double((clamped - floor) / -floor)
    }

    // MARK: - AVAudioRecorderDelegate

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self, weak recorder] in
            guard let recorder else { return }
            self?.recordingDidFinish(recorder, successfully: flag)
        }
    }

    func recordingDidFinish(_ recorder: RecordingSession, successfully flag: Bool) {
        guard audioRecorder === recorder, isRecording else { return }
        guard flag else {
            cancelRecording()
            lastError = "The recording was interrupted and couldn’t be completed."
            return
        }
        stopRecordingTimer()
        audioRecorder = nil
        isRecordingPaused = false
        isRecording = false
        restoreDefaultDevices()
        finishTakeAndSchedulePlayback()
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async { [weak self, weak recorder] in
            guard let recorder else { return }
            self?.recordingDidFail(recorder, error: error)
        }
    }

    func recordingDidFail(_ recorder: RecordingSession, error: Error?) {
        guard audioRecorder === recorder, isRecording else { return }
        cancelRecording()
        lastError = "Recording failed: \(error?.localizedDescription ?? "Audio encoding error.")"
    }

    private func finishTakeAndSchedulePlayback() {
        pruneStoredRecordings()
        guard let url = currentRecordingURL else { return }
        let schedulePlayback = { [weak self] in
            guard let self, !self.isRecording, self.currentRecordingURL == url else { return }
            self.playbackScheduler.schedule(after: self.playbackDelay) { [weak self] in
                guard let self, !self.isRecording, self.currentRecordingURL == url else { return }
                self.play(url: url)
            }
        }
        if playFeedbackSounds {
            feedbackSounds.play(.stop, completion: schedulePlayback)
        } else {
            schedulePlayback()
        }
    }

    func cancelRecording() {
        stopRecordingWithoutPlayback(discardTake: true)
    }

    /// Sleep and quit finish the file silently. Explicit cancellation and
    /// recorder failures discard only the unfinished take.
    func stopRecordingWithoutPlayback(discardTake: Bool) {
        feedbackSounds.cancel()
        isPreparingToRecord = false
        playbackScheduler.cancel()
        let hadCapture = audioRecorder != nil
        audioRecorder?.delegate = nil
        audioRecorder?.stop()
        if discardTake, hadCapture {
            recordingDuration = 0
            if let url = recordedFileURL {
                recordedFileURL = nil
                try? FileManager.default.removeItem(at: url)
            }
        }
        audioRecorder = nil
        stopRecordingTimer()
        isRecordingPaused = false
        isRecording = false
        restoreDefaultDevices()
        // A failed start or idle cancel captured nothing, so it replaces nothing.
        if hadCapture { pruneStoredRecordings() }
    }

    // MARK: - Playback

    func playRecording() {
        guard let url = recordedFileURL else {
            Log.audio.error("No recording to play")
            return
        }
        play(url: url)
    }

    /// Plays an arbitrary stored take, e.g. one picked from the menu bar.
    func play(url: URL) {
        guard !isRecording else { return }
        stopPlayback()
        lastError = nil

        do {
            let player = try makePlayer(url)
            // Only a readable file may become the current take: retention protects
            // that one alone, so a deleted URL would expose the real last take.
            recordedFileURL = url
            player.delegate = self
            player.volume = Float(playbackVolume)
            player.enableRate = true // must be set before prepareToPlay
            player.rate = Float(playbackSpeed)
            // Unplugged headphones shouldn't silence every take: fall back to the system output.
            if let uid = Self.outputDevice(selected: selectedOutputDeviceID, available: getAvailableOutputDevices().map(\.uid)) {
                player.currentDevice = uid
            }
            guard player.prepareToPlay(), player.play() else {
                lastError = "Playback couldn’t start. Check the selected output device."
                return
            }

            audioPlayer = player
            playbackURL = url
            isPlaying = true
            isPaused = false
            hasSoundStarted = false
            playbackProgress = 0.0
            startPlaybackTimer()
        } catch {
            lastError = "Playback failed: \(error.localizedDescription)"
            Log.audio.error("Failed to play recording: \(error.localizedDescription)")
            restoreDefaultDevices()
        }
    }

    private func startPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self = self, let player = self.audioPlayer else { return }

            // Only update progress when actually playing (not when paused)
            if player.isPlaying {
                if player.duration > 0 {
                    self.playbackProgress = player.currentTime / player.duration
                }
            }
        }
    }

    private func stopPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = nil
    }

    // MARK: - AVAudioPlayerDelegate

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self, weak player] in
            guard let self, let player, self.audioPlayer === player,
                  !player.isPlaying else { return } // Replayed before this callback ran.
            self.onPlaybackFinished()
            if !flag { self.lastError = "Playback ended unexpectedly." }
        }
    }

    private func onPlaybackFinished() {
        stopPlaybackTimer()
        isPlaying = false
        isPaused = false
        playbackProgress = 1.0
        restoreDefaultDevices()
        // The file stays put so the overlay can replay it, and so it can be saved.
    }

    var playbackDuration: TimeInterval { audioPlayer?.duration ?? 0 }

    func togglePlayback() {
        guard let player = audioPlayer else { return }
        if player.isPlaying {
            player.pause()
            isPaused = true
            stopPlaybackTimer()  // Stop timer when paused to save energy
        } else {
            if !isPlaying && playbackProgress >= 1 {
                replayRecording()
                return
            }
            guard player.play() else { lastError = "Playback couldn’t resume."; return }
            isPlaying = true
            isPaused = false
            startPlaybackTimer()  // Resume timer when playing
        }
    }

    func seek(to progress: Double) {
        guard let player = audioPlayer, progress.isFinite else { return }
        let progress = min(1, max(0, progress))
        let newTime = player.duration * progress
        player.currentTime = newTime
        playbackProgress = progress

        // If user interacts, show the UI immediately
        if !hasSoundStarted {
            hasSoundStarted = true
        }
    }

    func replayRecording() {
        guard let player = audioPlayer else { return }
        player.currentTime = 0
        guard player.play() else { lastError = "Playback couldn’t restart."; return }
        isPlaying = true
        isPaused = false
        playbackProgress = 0.0
        startPlaybackTimer()
    }

    func stopPlayback() {
        // Starting a take already stopped the player. Dismissing its old panel must
        // not interrupt the new take's cue or restore the input device under it.
        guard !isRecording else { return }
        feedbackSounds.cancel()
        playbackScheduler.cancel()
        stopPlaybackTimer()
        isPlaying = false
        isPaused = false
        hasSoundStarted = false
        playbackProgress = 0.0
        audioPlayer?.stop()
        audioPlayer = nil
        playbackURL = nil
        restoreDefaultDevices()
    }

    // MARK: - Recording files

    /// URL of the take currently loaded, if there is one on disk.
    var currentRecordingURL: URL? {
        guard let url = recordedFileURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// The newest take that is safe to copy. The file being recorded has no index yet,
    /// so a copy of it could never be opened.
    var latestFinishedRecordingURL: URL? {
        guard isRecording else { return currentRecordingURL ?? recentRecordings().first?.url }
        let active = recordedFileURL?.resolvingSymlinksInPath().path
        return recentRecordings().first { $0.url.resolvingSymlinksInPath().path != active }?.url
    }

    /// Releases the current take, deleting the file unless the user asked to keep
    /// recordings around. Nothing used to call this, so every recording ever made
    /// stayed in the temp directory forever.
    func discardCurrentRecording() {
        stopPlayback()

        guard let url = recordedFileURL else { return }
        recordedFileURL = nil
        if !keepRecordings {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Makes a take that is now capturing the current one, deleting the take it
    /// replaces unless the user asked to keep recordings around.
    private func replaceCurrentRecording(with url: URL) {
        let previous = recordedFileURL
        recordedFileURL = url
        if !keepRecordings, let previous {
            try? FileManager.default.removeItem(at: previous)
        }
    }

    /// Deletes anything left behind by a previous run, and trims the kept
    /// recordings back to the retention limit.
    func pruneStoredRecordings() {
        RecordingStore.prune(keeping: keepRecordings ? RecordingStore.retentionLimit : 0,
                            excluding: recordedFileURL, in: recordingDirectory ?? RecordingStore.directory)
    }

    func recentRecordings() -> [Recording] {
        RecordingStore.recentRecordings(in: recordingDirectory ?? RecordingStore.directory)
    }

    /// Moves a finished take to the Trash, so a mistaken click can be undone in Finder.
    func deleteRecording(_ url: URL) {
        let path = url.resolvingSymlinksInPath().path
        let isLoaded = recordedFileURL?.resolvingSymlinksInPath().path == path
        guard !(isRecording && isLoaded) else { return }
        if isLoaded {
            stopPlayback()
            recordedFileURL = nil
        }
        do { try trash(url) }
        catch { lastError = "The take couldn’t be deleted: \(error.localizedDescription)" }
        objectWillChange.send()
    }

    func getAvailableInputDevices() -> [AudioDevice] {
        AudioDevices.devices(for: .input)
    }

    func getAvailableOutputDevices() -> [AudioDevice] {
        AudioDevices.devices(for: .output)
    }

    static func outputDevice(selected: String?, available: [String]) -> String? {
        selected.flatMap { available.contains($0) ? $0 : nil }
    }

    // MARK: - Device routing

    /// Recording follows the system input; playback uses AVAudioPlayer's own device.
    private func applyInputDevice() {
        guard let uid = selectedInputDeviceUID else { return }
        let previous = AudioDevices.defaultDeviceUID(for: .input)
        guard previous != uid else { return }
        if AudioDevices.setDefaultDevice(uid: uid, for: .input) {
            previousDefaultInputUID = previous
            appliedInputUID = uid
        }
    }

    /// Respect a device change the user made while Parrot was recording.
    func restoreDefaultDevices() {
        defer { previousDefaultInputUID = nil; appliedInputUID = nil }
        guard let previous = previousDefaultInputUID,
              AudioDevices.defaultDeviceUID(for: .input) == appliedInputUID else { return }
        AudioDevices.setDefaultDevice(uid: previous, for: .input)
    }

}
