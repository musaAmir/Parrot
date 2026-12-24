//
//  AppDelegate.swift
//  Parrot
//
//  Main application delegate managing menubar, shortcuts, and recording
//

import Cocoa
import SwiftUI
import Carbon.HIToolbox
import AVFoundation
import Combine
import ServiceManagement
import UniformTypeIdentifiers
import os

/// Thread-safe snapshot of the current shortcuts.
///
/// The event tap is attached to the main run loop. Keep its per-keystroke work
/// small: copy settings only when bindings change, then read a stable snapshot
/// in the callback before dispatching audio work.
final class ShortcutSnapshot: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var hold: KeyBinding = .disabled
    private var toggle: KeyBinding = .disabled

    func update(hold: KeyBinding, toggle: KeyBinding) {
        os_unfair_lock_lock(&lock)
        self.hold = hold
        self.toggle = toggle
        os_unfair_lock_unlock(&lock)
    }

    func read() -> (hold: KeyBinding, toggle: KeyBinding) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return (hold, toggle)
    }
}

@MainActor class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let updates = UpdateController()
    var settingsController: ParrotSettingsController?
    private var shortcutPresses = ShortcutPressTracker()
    var statusItem: NSStatusItem?
    var audioManager: AudioManager!
    var permissionManager: PermissionManager!
    var settingsWindow: NSWindow?
    private var welcomeWindow: NSWindow?
    private var welcomeRecording: URL?
    private static let setupDismissedKey = "welcomeSetupDismissed"
    var permissionCheckTimer: Timer?
    var eventTapCreationFailed = false
    var cancellables = Set<AnyCancellable>()
    var launchAtLoginItem: NSMenuItem?
    var recentRecordingsItem: NSMenuItem?
    private var problemItem: NSMenuItem?

    // Global keyboard shortcut plumbing
    private var eventTap: CFMachPort?
    private var eventTapRunLoopSource: CFRunLoopSource?
    let shortcutSnapshot = ShortcutSnapshot()

    // Indicator windows
    var recordingIndicatorWindow: RecordingIndicatorWindow?
    var playbackIndicatorWindow: PlaybackIndicatorWindow?
    var overlayDismissTimer: Timer?
    var playbackOverlayShown = false

    // Smart shortcut state tracking
    var toggleShortcutPressTime: Date?
    var toggleShortcutHoldTimer: Timer?
    var toggleShortcutIsInHoldMode = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.setupDismissedKey) == nil {
            // Existing users can reopen setup from Permissions.
            defaults.set(defaults.bool(forKey: "hasLaunchedBefore"), forKey: Self.setupDismissedKey)
        }
        audioManager = AudioManager()
        permissionManager = PermissionManager()
        updates.start()

        // Apply appearance settings
        applyDockIconSetting()
        if audioManager.showMenuBarIcon {
            setupMenuBar()
        }

        setupIndicatorWindows()
        setupRecordingObservers()
        setupAppearanceObservers()
        setupShortcutObservers()
        setupGlobalKeyboardShortcut()
        setupEventTapRecovery()
        permissionManager.refreshPermissions()

        audioManager.pruneStoredRecordings()

        if eventTapCreationFailed {
            startPermissionMonitoring()
        }
        if !defaults.bool(forKey: Self.setupDismissedKey) {
            DispatchQueue.main.async { [weak self] in self?.openWelcomeSetup() }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        permissionManager?.refreshPermissions()
        if eventTapCreationFailed {
            checkAccessibilityPermissionAndRestart()
        }
    }

    func applyDockIconSetting() {
        NSApp.setActivationPolicy(audioManager.showDockIcon ? .regular : .accessory)
    }

    func setupAppearanceObservers() {
        // Observe dock icon changes
        audioManager.$showDockIcon
            .receive(on: DispatchQueue.main)
            .sink { [weak self] showDock in
                guard let self = self else { return }
                // Ensure at least one icon is visible
                if !showDock && !self.audioManager.showMenuBarIcon {
                    self.audioManager.showMenuBarIcon = true
                }
                NSApp.setActivationPolicy(showDock ? .regular : .accessory)
            }
            .store(in: &cancellables)

        // Observe menu bar icon changes
        audioManager.$showMenuBarIcon
            .receive(on: DispatchQueue.main)
            .sink { [weak self] showMenuBar in
                guard let self = self else { return }
                // Ensure at least one icon is visible
                if !showMenuBar && !self.audioManager.showDockIcon {
                    self.audioManager.showDockIcon = true
                }
                if showMenuBar && self.statusItem == nil {
                    self.setupMenuBar()
                } else if !showMenuBar && self.statusItem != nil {
                    NSStatusBar.system.removeStatusItem(self.statusItem!)
                    self.statusItem = nil
                }
            }
            .store(in: &cancellables)
    }

    func setupIndicatorWindows() {
        recordingIndicatorWindow = RecordingIndicatorWindow(audioManager: audioManager, appDelegate: self)
        playbackIndicatorWindow = PlaybackIndicatorWindow(audioManager: audioManager)
        playbackIndicatorWindow?.onClose = { [weak self] in self?.dismissPlaybackOverlay() }
        playbackIndicatorWindow?.onInteraction = { [weak self] scrubbing in
            guard let self else { return }
            self.resetOverlayDismissTimer()
            if !scrubbing && !self.audioManager.isPlaying {
                self.startOverlayDismissTimer()
            }
        }
    }

    func dismissPlaybackOverlay() {
        resetOverlayDismissTimer()
        playbackOverlayShown = false
        playbackIndicatorWindow?.hide()
        audioManager.stopPlayback()
    }

    func resetPanelPositions() {
        recordingIndicatorWindow?.resetPosition()
        playbackIndicatorWindow?.resetPosition()
    }

    func resetOverlayDismissTimer() {
        overlayDismissTimer?.invalidate()
        overlayDismissTimer = nil
    }

    func startOverlayDismissTimer() {
        // Only start timer if overlay was shown
        guard playbackOverlayShown, playbackIndicatorWindow?.isScrubbing != true else { return }

        overlayDismissTimer?.invalidate()
        overlayDismissTimer = Timer.scheduledTimer(withTimeInterval: audioManager.overlayDismissDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.playbackIndicatorWindow?.hide()
                self.playbackOverlayShown = false
                self.overlayDismissTimer = nil
            }
        }
    }

    func setupRecordingObservers() {
        // Observe recording state changes
        audioManager.$isRecording
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording in
                if isRecording {
                    self?.resetOverlayDismissTimer()
                    self?.playbackOverlayShown = false
                    self?.playbackIndicatorWindow?.hide()
                    self?.recordingIndicatorWindow?.show()
                } else {
                    self?.recordingIndicatorWindow?.hide()
                }
            }
            .store(in: &cancellables)

        audioManager.$showPlaybackIndicator.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                if !enabled {
                    self.resetOverlayDismissTimer()
                    self.playbackOverlayShown = false
                    self.playbackIndicatorWindow?.hide()
                } else if self.audioManager.isPlaying {
                    self.playbackOverlayShown = true
                    self.playbackIndicatorWindow?.show()
                }
            }.store(in: &cancellables)

        // Observe playback state changes
        audioManager.$isPlaying
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isPlaying in
                guard let self = self else { return }
                if isPlaying && self.audioManager.showPlaybackIndicator {
                    self.resetOverlayDismissTimer()
                    self.playbackIndicatorWindow?.show()
                    self.playbackOverlayShown = true
                } else if !isPlaying {
                    // Playback finished - start the dismiss timer
                    self.startOverlayDismissTimer()
                }
            }
            .store(in: &cancellables)
    }

    func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "waveform.badge.microphone", accessibilityDescription: "Parrot")
        }

        let menu = NSMenu()
        menu.delegate = self
        // menuNeedsUpdate decides what is enabled; automatic enabling would overrule it.
        menu.autoenablesItems = false

        problemItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        problemItem?.isEnabled = false
        problemItem?.isHidden = true
        menu.addItem(problemItem!)

        let saveItem = NSMenuItem(title: "Save Last Recording…", action: #selector(saveLastRecording), keyEquivalent: "s")
        saveItem.target = self
        menu.addItem(saveItem)

        let libraryItem = NSMenuItem(title: "Recordings…", action: #selector(openRecordings), keyEquivalent: "r")
        libraryItem.target = self
        menu.addItem(libraryItem)

        recentRecordingsItem = NSMenuItem(title: "Recent Recordings", action: nil, keyEquivalent: "")
        recentRecordingsItem?.submenu = NSMenu()
        menu.addItem(recentRecordingsItem!)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: "Settings", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let setupItem = NSMenuItem(title: "Welcome Setup…", action: #selector(openWelcomeSetup), keyEquivalent: "")
        setupItem.target = self
        menu.addItem(setupItem)

        launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginItem?.target = self
        updateLaunchAtLoginState()
        menu.addItem(launchAtLoginItem!)

        let updateItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)
        let automaticItem = NSMenuItem(title: "Check for Updates Automatically", action: #selector(toggleAutomaticUpdates), keyEquivalent: "")
        automaticItem.target = self
        menu.addItem(automaticItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    // MARK: - Recordings menu

    /// Rebuilt each time the menu opens rather than kept in sync, since the list
    /// only matters while it is on screen.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu == statusItem?.menu else { return }

        updateLaunchAtLoginState()
        // A failed shortcut recording otherwise only flashes the panel, with no reason given.
        problemItem?.title = audioManager.lastError ?? ""
        problemItem?.isHidden = audioManager.lastError == nil
        menu.items.first(where: { $0.action == #selector(checkForUpdates) })?.isEnabled = updates.canCheckForUpdates
        menu.items.first(where: { $0.action == #selector(toggleAutomaticUpdates) })?.state = updates.automaticallyChecksForUpdates ? .on : .off

        let submenu = NSMenu()
        let recordings = audioManager.recentRecordings().filter { $0.url != audioManager.currentRecordingURL || !audioManager.isRecording }

        if recordings.isEmpty {
            let empty = NSMenuItem(title: "No recordings yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated

            for recording in recordings {
                let when = formatter.localizedString(for: recording.createdAt, relativeTo: Date())
                let item = NSMenuItem(
                    title: "\(recording.displayName)  ·  \(when)",
                    action: #selector(playRecentRecording(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = recording.url
                submenu.addItem(item)
            }

            submenu.addItem(NSMenuItem.separator())
            let reveal = NSMenuItem(title: "Show in Finder", action: #selector(revealRecordingsFolder), keyEquivalent: "")
            reveal.target = self
            submenu.addItem(reveal)
        }

        recentRecordingsItem?.submenu = submenu
        recentRecordingsItem?.isEnabled = !recordings.isEmpty
    }

    @objc func playRecentRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        audioManager.play(url: url)
    }

    @objc func revealRecordingsFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([RecordingStore.directory])
    }

    @objc func saveLastRecording() {
        guard let source = audioManager.latestFinishedRecordingURL else {
            let alert = NSAlert()
            alert.messageText = "Nothing to Save"
            alert.informativeText = "Record something first, then save it from here."
            alert.runModal()
            return
        }

        saveRecording(source)
    }

    func saveRecording(_ source: URL) {
        // A save panel needs a real app to attach to, so make sure we have one.
        let wasAccessory = NSApp.activationPolicy() == .accessory
        if wasAccessory { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)

        let panel = NSSavePanel()
        panel.title = "Save Recording"
        panel.allowedContentTypes = [.mpeg4Audio]
        panel.nameFieldStringValue = "Parrot Recording.m4a"
        panel.canCreateDirectories = true

        if panel.runModal() == .OK, let destination = panel.url {
            do {
                if source.standardizedFileURL != destination.standardizedFileURL {
                    try Data(contentsOf: source, options: .mappedIfSafe).write(to: destination, options: .atomic)
                }
                Log.audio.info("Saved recording")
            } catch {
                Log.audio.error("Failed to save recording: \(error.localizedDescription)")
                let alert = NSAlert(error: error)
                alert.runModal()
            }
        }

        if wasAccessory && !audioManager.showDockIcon && settingsWindow == nil {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ application: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if welcomeWindow != nil {
            openWelcomeSetup()
        } else {
            openSettings()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Never leave the user's machine routed to a device we borrowed.
        audioManager.stopRecordingWithoutPlayback(discardTake: false)
        // With "Keep recent recordings" off, the last take must not outlive the app.
        audioManager.discardCurrentRecording()
        audioManager.saveSettings()
        removeEventTap()
        audioManager.pruneStoredRecordings()

        // Clean up all timers to prevent energy usage
        stopPermissionMonitoring()
        overlayDismissTimer?.invalidate()
        overlayDismissTimer = nil
        toggleShortcutHoldTimer?.invalidate()
        toggleShortcutHoldTimer = nil
    }

    private func beginShortcutRecording() {
        // A key release can arrive while the system prompt is open. Have users
        // grant access from a button so approval cannot start a stray take.
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            openWelcomeSetup()
            return
        }
        audioManager.startRecording()
    }

    private func beginManualRecording(in window: NSWindow, started: ((URL) -> Void)? = nil) {
        guard !audioManager.isRecording else { return }
        permissionManager.checkMicrophonePermission()
        if permissionManager.microphoneStatus == .denied {
            permissionManager.openSystemPreferences(for: "microphone")
            return
        }
        permissionManager.requestMicrophonePermission { [weak self, weak window] granted in
            guard granted, let self, window?.isVisible == true, !self.audioManager.isRecording else { return }
            self.audioManager.startRecording()
            if self.audioManager.isRecording, let url = self.audioManager.currentRecordingURL {
                started?(url)
            }
        }
    }

    func setupGlobalKeyboardShortcut() {
        guard eventTap == nil else { reenableEventTapIfNeeded(); return }
        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { proxy, type, event, refcon in
                let appDelegate = Unmanaged<AppDelegate>.fromOpaque(refcon!).takeUnretainedValue()
                return MainActor.assumeIsolated {
                    appDelegate.handleGlobalKeyEvent(proxy: proxy, type: type, event: event)
                }
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Log.shortcuts.error("Failed to create event tap. Accessibility permission is missing.")
            eventTapCreationFailed = true
            return
        }

        eventTap = tap
        eventTapRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), eventTapRunLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTapCreationFailed = false

        Log.shortcuts.info("Global keyboard shortcuts enabled.")
    }

    /// Turns the tap back on after macOS has switched it off.
    ///
    /// The system disables an event tap whose callback took too long, and again
    /// across some sleep/wake and fast-user-switch transitions. Without this the
    /// shortcuts stop working silently and stay dead until the app is relaunched.
    func reenableEventTapIfNeeded() {
        guard let tap = eventTap else {
            // Never got a tap in the first place - usually a missing permission.
            // Try once more in case it has since been granted.
            setupGlobalKeyboardShortcut()
            return
        }
        guard !CGEvent.tapIsEnabled(tap: tap) else { return }
        guard AXIsProcessTrusted() else { accessibilityAccessWasRemoved(); return }
        Log.shortcuts.notice("Event tap was disabled by the system; re-enabling.")
        CGEvent.tapEnable(tap: tap, enable: true)
        finishMissedPresses()
    }

    func setupEventTapRecovery() {
        // Taps commonly die across sleep/wake and fast user switching.
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        // Also stop when another user takes over the screen: the shortcut can't be released
        // from here any more, and the microphone would record them.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.shortcutPresses.reset()
                    self?.toggleShortcutHoldTimer?.invalidate()
                    self?.toggleShortcutIsInHoldMode = false
                    self?.audioManager.stopRecordingWithoutPlayback(discardTake: false)
                    self?.audioManager.stopPlayback()
                }
            }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspaceCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reenableEventTapIfNeeded()
                }
            }
        }
    }

    nonisolated static func cgFlags(_ modifiers: NSEvent.ModifierFlags) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        return flags
    }

    /// Copies the current shortcut settings into the lock-protected snapshot the
    /// event tap callback reads.
    func publishShortcutSnapshot() {
        shortcutSnapshot.update(
            hold: KeyBinding(
                keyCode: audioManager.shortcutKeyCode,
                flags: Self.cgFlags(audioManager.shortcutModifierFlags),
                isEnabled: audioManager.holdModeEnabled
            ),
            toggle: KeyBinding(
                keyCode: audioManager.toggleShortcutKeyCode,
                flags: Self.cgFlags(audioManager.toggleShortcutModifierFlags),
                isEnabled: audioManager.toggleModeEnabled
            )
        )
    }

    func setupShortcutObservers() {
        publishShortcutSnapshot()
        Publishers.MergeMany([
            audioManager.$shortcutKeyCode.map { _ in }.eraseToAnyPublisher(),
            audioManager.$shortcutModifierFlags.map { _ in }.eraseToAnyPublisher(),
            audioManager.$toggleShortcutKeyCode.map { _ in }.eraseToAnyPublisher(),
            audioManager.$toggleShortcutModifierFlags.map { _ in }.eraseToAnyPublisher(),
            audioManager.$holdModeEnabled.map { _ in }.eraseToAnyPublisher(),
            audioManager.$toggleModeEnabled.map { _ in }.eraseToAnyPublisher()
        ])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.publishShortcutSnapshot() }
            .store(in: &cancellables)
    }

    func handleGlobalKeyEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // macOS switches the tap off if this callback is ever too slow, and tells
        // us by delivering one of these two event types. Turning it straight back
        // on is the only thing that keeps the shortcuts alive.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if AXIsProcessTrusted() {
                if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                finishMissedPresses()
            } else {
                // Access was withdrawn. Fighting macOS for the tap can stall the keyboard.
                DispatchQueue.main.async { [weak self] in self?.accessibilityAccessWasRemoved() }
            }
            return nil
        }

        guard type == .keyDown || type == .keyUp else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) == 1
        let flags = event.flags.intersection([.maskCommand, .maskAlternate, .maskShift, .maskControl])

        let (hold, toggle) = shortcutSnapshot.read()

        // Let the focused shortcut field capture keys without starting audio.
        if let field = NSApp.keyWindow?.firstResponder as? ShortcutRecorderView, field.isRecording {
            return Unmanaged.passUnretained(event)
        }
        guard let action = shortcutPresses.handle(keyCode: keyCode, flags: flags,
            isDown: type == .keyDown, isRepeat: isRepeat, hold: hold, toggle: toggle) else {
            return Unmanaged.passUnretained(event)
        }
        perform(action)
        return nil
    }

    private func perform(_ action: ShortcutPressTracker.Action) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch action {
            case .holdDown: self.beginShortcutRecording()
            case .holdUp: self.audioManager.stopRecordingAndPlayback()
            case .toggleDown: self.beginToggleShortcutPress()
            case .toggleUp: self.endToggleShortcutPress()
            case .consume: break
            }
        }
    }

    private func finishMissedPresses() {
        for action in shortcutPresses.releaseMissedKeys(isDown: { CGEventSource.keyState(.hidSystemState, key: $0) }) {
            perform(action)
        }
    }

    private func accessibilityAccessWasRemoved() {
        guard eventTap != nil else { return }
        Log.shortcuts.notice("Accessibility access was removed; shortcuts are off until it returns.")
        // Nothing will report the release now, so end a held recording here.
        for action in shortcutPresses.releaseMissedKeys(isDown: { _ in false }) where action == .holdUp { perform(action) }
        toggleShortcutHoldTimer?.invalidate()
        toggleShortcutHoldTimer = nil
        removeEventTap()
        eventTapCreationFailed = true
        permissionManager.refreshPermissions()
        startPermissionMonitoring()
    }

    private func removeEventTap() {
        if let eventTap { CFMachPortInvalidate(eventTap) }
        if let eventTapRunLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapRunLoopSource, .commonModes) }
        eventTap = nil
        eventTapRunLoopSource = nil
    }

    // MARK: - Toggle shortcut press handling

    /// A tap starts/stops recording; holding past `toggleHoldThreshold` instead
    /// behaves like the hold shortcut, so a long press never leaves a recording
    /// running by accident.
    private static let toggleHoldThreshold: TimeInterval = 1.5

    private func beginToggleShortcutPress() {
        toggleShortcutPressTime = Date()
        toggleShortcutIsInHoldMode = false

        toggleShortcutHoldTimer?.invalidate()
        toggleShortcutHoldTimer = Timer.scheduledTimer(
            withTimeInterval: Self.toggleHoldThreshold, repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                Log.shortcuts.debug("Toggle shortcut held past threshold - switching to hold mode")
                self.toggleShortcutIsInHoldMode = true
                self.beginShortcutRecording()
            }
        }
    }

    private func endToggleShortcutPress() {
        toggleShortcutHoldTimer?.invalidate()
        toggleShortcutHoldTimer = nil

        if toggleShortcutIsInHoldMode {
            audioManager.stopRecordingAndPlayback()
            toggleShortcutIsInHoldMode = false
        } else if audioManager.isRecording {
            audioManager.stopRecordingAndPlayback()
        } else {
            beginShortcutRecording()
        }

        toggleShortcutPressTime = nil
    }

    @objc func openWelcomeSetup() {
        if NSApp.activationPolicy() == .accessory {
            NSApp.setActivationPolicy(.regular)
        }
        let window: NSWindow
        if let existing = welcomeWindow {
            window = existing
        } else {
            window = NSWindow()
            window.title = "Parrot Setup"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentViewController = NSHostingController(rootView: WelcomeSetupView(
                audio: audioManager, permissions: permissionManager,
                record: { [weak self, weak window] completion in
                    guard let self, let window else { return }
                    self.beginManualRecording(in: window) { url in
                        self.welcomeRecording = url
                        completion(url)
                    }
                },
                close: { [weak window] in window?.close() }
            ))
            window.center()
            welcomeWindow = window
        }
        permissionManager.refreshPermissions()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openRecordings() {
        openSettings()
        settingsController?.select(.recordings)
    }

    @objc func openSettings() {
        // Temporarily switch to regular app to show window properly
        if NSApp.activationPolicy() == .accessory {
            NSApp.setActivationPolicy(.regular)
        }

        if settingsWindow == nil {
            let controller = ParrotSettingsController(audio: audioManager, permissions: permissionManager, updates: updates,
                save: { [weak self] url in self?.saveRecording(url) },
                resetPanels: { [weak self] in self?.resetPanelPositions() },
                stopPlayback: { [weak self] in self?.dismissPlaybackOverlay() },
                startRecording: { [weak self] in
                    guard let self, let window = self.settingsWindow else { return }
                    self.beginManualRecording(in: window)
                },
                openWelcome: { [weak self] in self?.openWelcomeSetup() })
            settingsController = controller
            settingsWindow = controller.window
            settingsWindow?.delegate = self
        }

        permissionManager.refreshPermissions()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeSettingsWindow() {
        settingsWindow?.close()
        settingsWindow = nil
        // Restore accessory mode if dock icon should be hidden
        if !audioManager.showDockIcon {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window == welcomeWindow {
            UserDefaults.standard.set(true, forKey: Self.setupDismissedKey)
            welcomeWindow = nil
            if audioManager.isRecording, let welcomeRecording, audioManager.currentRecordingURL == welcomeRecording {
                audioManager.cancelRecording()
            }
            welcomeRecording = nil
        } else if window == settingsWindow {
            settingsWindow = nil
            settingsController = nil
        }
        if welcomeWindow == nil && settingsWindow == nil {
            applyDockIconSetting()
        }
    }

    @objc func checkForUpdates() { updates.checkForUpdates() }

    @objc func toggleAutomaticUpdates() {
        updates.setAutomaticallyChecksForUpdates(!updates.automaticallyChecksForUpdates)
    }

    @objc func quit() {
        NSApplication.shared.terminate(nil)
    }

    @objc func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            Log.app.error("Failed to toggle launch at login: \(error.localizedDescription)")
        }
        updateLaunchAtLoginState()
    }

    func updateLaunchAtLoginState() {
        let isEnabled = SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval
        launchAtLoginItem?.state = isEnabled ? .on : .off
    }

    // MARK: - Permission Monitoring

    func startPermissionMonitoring() {
        // Check if already granted before starting timer
        let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false]
        if AXIsProcessTrustedWithOptions(options) {
            Log.permissions.info("Accessibility permission already granted")
            return
        }

        permissionCheckTimer?.invalidate()
        // Check every 3 seconds instead of every 1 second to reduce energy usage
        permissionCheckTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkAccessibilityPermissionAndRestart()
            }
        }
    }

    func stopPermissionMonitoring() {
        permissionCheckTimer?.invalidate()
        permissionCheckTimer = nil
    }

    func checkAccessibilityPermissionAndRestart() {
        let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false]
        guard AXIsProcessTrustedWithOptions(options) else { return }

        Log.permissions.info("Accessibility permission granted; enabling shortcuts")
        stopPermissionMonitoring()
        permissionManager.refreshPermissions()

        // The tap can be created now that we are trusted, so there is no longer
        // any reason to relaunch the app out from under the user.
        setupGlobalKeyboardShortcut()
    }
}
