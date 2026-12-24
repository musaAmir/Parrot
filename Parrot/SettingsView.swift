import AppKit
import SwiftUI
import Combine
import ServiceManagement

// The same native window, sidebar, card spacing and controls used by Hush.
final class ParrotSettingsController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    enum Page: Int, CaseIterable {
        case general, appearance, shortcuts, audio, recordings, permissions
        var title: String { ["General", "Appearance", "Shortcuts", "Audio", "Recordings", "Permissions"][rawValue] }
        var symbol: String { ["gearshape.fill", "circle.lefthalf.filled", "command", "speaker.wave.2.fill", "waveform", "lock.shield.fill"][rawValue] }
        var color: NSColor { [.systemGray, .systemPink, .systemTeal, .systemBlue, .systemOrange, .systemIndigo][rawValue] }
    }
    private let audio: AudioManager
    private let permissions: PermissionManager
    private let updates: UpdateController
    private let save: (URL) -> Void
    private let resetPanels: () -> Void
    private let stopPlayback: () -> Void
    private let startRecording: () -> Void
    private let openWelcome: () -> Void
    private let navigation = NSTableView()
    private let scroll = NSScrollView()
    private var selected: Page = .general
    private var subscriptions = Set<AnyCancellable>()
    private var refreshPending = false
    private var previewsPaused = false
    private let width: CGFloat = 512
    private static let cardColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.05) : NSColor(white: 0, alpha: 0.04)
    }

    init(audio: AudioManager, permissions: PermissionManager, updates: UpdateController, save: @escaping (URL) -> Void, resetPanels: @escaping () -> Void, stopPlayback: @escaping () -> Void, startRecording: @escaping () -> Void, openWelcome: @escaping () -> Void) {
        self.audio = audio; self.permissions = permissions; self.updates = updates; self.save = save; self.resetPanels = resetPanels
        self.stopPlayback = stopPlayback
        self.startRecording = startRecording
        self.openWelcome = openWelcome
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 640), styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "General"; window.isReleasedWhenClosed = false
        window.toolbar = NSToolbar(identifier: "ParrotSettings")
        window.toolbarStyle = .unified
        window.contentMinSize = NSSize(width: 780, height: 480)
        super.init(window: window)

        let sidebar = NSViewController(); sidebar.view = NSView()
        navigation.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("section")))
        navigation.headerView = nil; navigation.style = .sourceList; navigation.rowHeight = 32
        navigation.intercellSpacing = NSSize(width: 0, height: 2); navigation.backgroundColor = .clear
        navigation.allowsEmptySelection = false; navigation.allowsMultipleSelection = false
        navigation.focusRingType = .none; navigation.delegate = self; navigation.dataSource = self
        navigation.setAccessibilityLabel("Settings sections")
        let sidebarScroll = NSScrollView(); sidebarScroll.drawsBackground = false; sidebarScroll.documentView = navigation
        sidebarScroll.automaticallyAdjustsContentInsets = false
        sidebarScroll.translatesAutoresizingMaskIntoConstraints = false; sidebar.view.addSubview(sidebarScroll)
        NSLayoutConstraint.activate([
            sidebarScroll.topAnchor.constraint(equalTo: sidebar.view.safeAreaLayoutGuide.topAnchor, constant: 6),
            sidebarScroll.leadingAnchor.constraint(equalTo: sidebar.view.leadingAnchor),
            sidebarScroll.trailingAnchor.constraint(equalTo: sidebar.view.trailingAnchor),
            sidebarScroll.bottomAnchor.constraint(equalTo: sidebar.view.bottomAnchor, constant: -12)
        ])
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        let detail = NSViewController(); detail.view = scroll
        let split = NSSplitViewController()
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 200; sidebarItem.maximumThickness = 230; sidebarItem.canCollapse = false
        split.addSplitViewItem(sidebarItem)
        let detailItem = NSSplitViewItem(viewController: detail); detailItem.titlebarSeparatorStyle = .none
        split.addSplitViewItem(detailItem); window.contentViewController = split
        navigation.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        window.setContentSize(NSSize(width: 800, height: 640)); window.center()
        let recordingChanges = Publishers.MergeMany([
            audio.$isRecording.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            audio.$isPreparingToRecord.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            audio.$isRecordingPaused.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            audio.$playbackURL.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher()
        ])
        recordingChanges.sink { [weak self] in
            guard let self, self.selected == .recordings else { return }
            self.refreshSoon()
        }.store(in: &subscriptions)
        permissions.$microphoneStatus.removeDuplicates().dropFirst().sink { [weak self] _ in
            guard let self, self.selected == .recordings || self.selected == .permissions else { return }
            self.refreshSoon()
        }.store(in: &subscriptions)
        audio.$lastError.removeDuplicates().dropFirst().sink { [weak self] _ in self?.refreshSoon() }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).sink { [weak self] _ in
            guard let self else { return }
            self.permissions.refreshPermissions()
            if self.selected != .appearance { self.refreshSoon() }
        }.store(in: &subscriptions)
        render()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func select(_ page: Page) { navigation.selectRowIndexes(IndexSet(integer: page.rawValue), byExtendingSelection: false) }
    func numberOfRows(in tableView: NSTableView) -> Int { Page.allCases.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let page = Page.allCases[row], cell = NSTableCellView()
        let badge = NSView(); badge.wantsLayer = true; badge.layer?.backgroundColor = page.color.cgColor
        badge.layer?.cornerRadius = 6; badge.layer?.cornerCurve = .continuous
        let image = symbol(page.symbol, size: 12); image.contentTintColor = .white
        let text = NSTextField(labelWithString: page.title); cell.textField = text
        [badge, image, text].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        badge.addSubview(image); cell.addSubview(badge); cell.addSubview(text)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4), badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 22), badge.heightAnchor.constraint(equalToConstant: 22),
            image.centerXAnchor.constraint(equalTo: badge.centerXAnchor), image.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            text.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 8), text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -8)
        ])
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let page = Page(rawValue: navigation.selectedRow) else { return }
        window?.makeFirstResponder(navigation); selected = page; render()
    }
    private func refreshSoon() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshPending = false
            self.render()
        }
    }
    private func render() {
        guard isWindowLoaded else { return }
        let origin = scroll.contentView.bounds.origin
        let content: NSStackView
        switch selected {
        case .general: content = general()
        case .appearance: content = appearance()
        case .shortcuts: content = shortcuts()
        case .audio: content = audioPage()
        case .recordings: content = recordings()
        case .permissions: content = permissionPage()
        }
        if let error = audio.lastError { content.insertArrangedSubview(detail(error), at: 0) }
        let document = SettingsDocumentView()
        content.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(content); scroll.documentView = document
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.widthAnchor.constraint(equalToConstant: width + 28), content.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            content.topAnchor.constraint(equalTo: document.topAnchor, constant: 12), content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -28)
        ])
        window?.title = selected.title; window?.layoutIfNeeded()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(-scroll.contentInsets.top, min(origin.y, document.frame.height - scroll.contentSize.height))))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
    private func toggle(_ title: String, _ key: ReferenceWritableKeyPath<AudioManager, Bool>, refresh: Bool = false) -> NSView {
        let control = SettingsSwitch(); control.state = audio[keyPath: key] ? .on : .off; control.setAccessibilityLabel(title)
        control.changed = { [weak self] value in
            guard let self else { return }; self.audio[keyPath: key] = value
            if refresh { self.refreshSoon() }
        }
        return row(label(title), control)
    }
    private func button(_ title: String, _ action: @escaping () -> Void) -> NSButton {
        let button = SettingsButton(title: title, target: nil, action: nil); button.pressed = action; button.target = button; button.action = NSSelectorFromString("invoke"); return button
    }
    private func slider(_ title: String, _ key: ReferenceWritableKeyPath<AudioManager, Double>, range: ClosedRange<Double>, format: @escaping (Double) -> String) -> NSView {
        let value = NSTextField(labelWithString: format(audio[keyPath: key])); valueLabel(value)
        let control = SettingsSlider(value: audio[keyPath: key], minValue: range.lowerBound, maxValue: range.upperBound, target: nil, action: nil)
        control.target = control; control.action = NSSelectorFromString("invoke"); control.isContinuous = true; control.setAccessibilityLabel(title); control.widthAnchor.constraint(equalToConstant: 220).isActive = true
        control.changed = { [weak self] number in self?.audio[keyPath: key] = number; value.stringValue = format(number) }
        return row(label(title), control, value)
    }
    private func general() -> NSStackView {
        let stack = page()
        let login = SettingsSwitch(); login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        login.setAccessibilityLabel("Launch Parrot at login")
        login.changed = { [weak self] enabled in
            do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { NSAlert(error: error).runModal() }
            self?.refreshSoon()
        }
        stack.addArrangedSubview(group("Startup", [row(label("Launch Parrot at login"), login)]))
        stack.addArrangedSubview(group("Recording", [toggle("Keep recent recordings", \.keepRecordings), slider("Maximum length", \.maxRecordingDuration, range: 10...600) { String(format: "%d:%02d", Int($0) / 60, Int($0) % 60) }], footer: [detail("Your latest 10 takes stay on this Mac. Save a copy from Recordings to keep a take permanently.")]))
        stack.addArrangedSubview(group("Feedback", [toggle("Play start sound", \.playStartSound), toggle("Play stop sound", \.playFeedbackSounds)], footer: [detail("A soft tap plays as recording begins, with no added wait. Speakers may be picked up by the microphone. The stop sound plays after the microphone closes.")]))
        let automatic = SettingsSwitch(); automatic.state = updates.automaticallyChecksForUpdates ? .on : .off
        automatic.setAccessibilityLabel("Check for updates automatically")
        automatic.changed = { [weak self] in self?.updates.setAutomaticallyChecksForUpdates($0) }
        let check = button("Check Now") { [weak self] in self?.updates.checkForUpdates() }; check.isEnabled = updates.canCheckForUpdates
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–"
        stack.addArrangedSubview(group("Updates", [row(label("Check for updates automatically"), automatic), row(label("Parrot \(version)"), check)], footer: [detail(updates.startupError ?? "Updates come from Parrot releases on GitHub.")]))
        return stack
    }
    private func appearance() -> NSStackView {
        let stack = page()
        let previewSpacing: CGFloat = 6
        let previews = NSHostingView(rootView: PanelPreviews(
            audio: audio, spacing: previewSpacing, paused: previewsPaused,
            onStateChange: { [weak self] in self?.previewsPaused = $0 }
        ))
        previews.widthAnchor.constraint(equalToConstant: width + 28).isActive = true
        let recordingSize = PanelMetrics.windowSize(for: PanelMetrics.recordingBody(controls: audio.showRecordingControls))
        let playbackSize = PanelMetrics.windowSize(for: PanelMetrics.playbackBody)
        previews.heightAnchor.constraint(equalToConstant: recordingSize.height + playbackSize.height + PanelPreviews.pickerHeight + 2 * previewSpacing).isActive = true
        stack.addArrangedSubview(previews)
        let shape = SettingsPopup(frame: .zero, pullsDown: false)
        shape.addItems(withTitles: PanelShape.allCases.map(\.title))
        shape.selectItem(at: PanelShape.allCases.firstIndex(of: audio.panelShape) ?? 0)
        shape.setAccessibilityLabel("Panel shape")
        shape.changed = { [weak self] index in
            guard PanelShape.allCases.indices.contains(index) else { return }
            self?.audio.panelShape = PanelShape.allCases[index]
        }
        stack.addArrangedSubview(group("Panel style", [row(label("Shape"), shape), row(label("Position"), button("Reset Panel Positions") { [weak self] in self?.resetPanels() })],
            footer: [detail("Both panels use the same shape. Drag either panel by its grip to move it; positions are remembered separately.")]))
        stack.addArrangedSubview(group("Recording panel", [toggle("Show pause and stop buttons", \.showRecordingControls, refresh: true)], footer: [detail("Pause keeps the take open. Stop & Listen finishes the take and plays it back.")]))
        stack.addArrangedSubview(group("Playback panel", [toggle("Show playback controls", \.showPlaybackIndicator), slider("Dismiss after playback", \.overlayDismissDelay, range: 1...20) { "\(Int($0)) s" }], footer: [detail("Use the × button to close the panel and stop playback immediately.")]))
        stack.addArrangedSubview(group("Visibility", [toggle("Show in Dock", \.showDockIcon), toggle("Show in menu bar", \.showMenuBarIcon)], footer: [detail("At least one icon stays visible so you can always reopen Parrot.")]))
        return stack
    }
    private func shortcuts() -> NSStackView {
        let stack = page()
        for hold in [true, false] {
            let recorder = ShortcutRecorderView()
            recorder.keyCode = hold ? audio.shortcutKeyCode : audio.toggleShortcutKeyCode
            recorder.modifierFlags = hold ? audio.shortcutModifierFlags : audio.toggleShortcutModifierFlags
            recorder.isCaptureEnabled = hold ? audio.holdModeEnabled : audio.toggleModeEnabled
            recorder.alphaValue = recorder.isCaptureEnabled ? 1 : 0.45
            recorder.widthAnchor.constraint(equalToConstant: 140).isActive = true; recorder.heightAnchor.constraint(equalToConstant: 26).isActive = true
            recorder.setAccessibilityLabel(hold ? "Hold to record shortcut" : "Tap to record shortcut")
            recorder.onShortcutCapture = { [weak self] code, flags in
                guard let self else { return }
                if hold { self.audio.shortcutKeyCode = code; self.audio.shortcutModifierFlags = flags }
                else { self.audio.toggleShortcutKeyCode = code; self.audio.toggleShortcutModifierFlags = flags }
                self.refreshSoon()
            }
            stack.addArrangedSubview(group(hold ? "Hold" : "Tap", [toggle(hold ? "Hold to record" : "Tap to record", hold ? \.holdModeEnabled : \.toggleModeEnabled, refresh: true), row(label("Shortcut"), recorder)], footer: [detail(hold ? "Hold while speaking. Release to finish and listen." : "Tap to start. Tap again to finish and listen. Holding for 1.5 seconds uses hold mode.")]))
        }
        if audio.holdModeEnabled && audio.toggleModeEnabled && audio.shortcutKeyCode == audio.toggleShortcutKeyCode && audio.shortcutModifierFlags == audio.toggleShortcutModifierFlags {
            stack.addArrangedSubview(detail("These shortcuts match. Choose a different shortcut for one mode; only Hold will respond."))
        }
        stack.addArrangedSubview(detail("Click a shortcut, then press a key with Control, Option or Command. Escape cancels."))
        return stack
    }
    private func device(_ title: String, devices: [AudioDevice], key: ReferenceWritableKeyPath<AudioManager, String?>) -> NSView {
        let menu = SettingsPopup(frame: .zero, pullsDown: false); let ids: [String?] = [nil] + devices.map { Optional($0.uid) }
        menu.addItems(withTitles: ["System Default"] + devices.map(\.name)); menu.setAccessibilityLabel(title)
        if let index = ids.firstIndex(of: audio[keyPath: key]) { menu.selectItem(at: index) }
        else { menu.addItem(withTitle: "Unavailable device"); menu.selectItem(at: ids.count) }
        menu.changed = { [weak self] index in if ids.indices.contains(index) { self?.audio[keyPath: key] = ids[index] } }
        return row(label(title), menu)
    }
    private func audioPage() -> NSStackView {
        let stack = page()
        stack.addArrangedSubview(group("Devices", [device("Microphone", devices: audio.getAvailableInputDevices(), key: \.selectedInputDeviceUID), device("Playback output", devices: audio.getAvailableOutputDevices(), key: \.selectedOutputDeviceID), row(label("Connected devices"), button("Refresh") { [weak self] in self?.render() })]))
        stack.addArrangedSubview(group("Playback", [slider("Playback delay", \.playbackDelay, range: 0...5) { String(format: "%.1f s", $0) }, slider("Volume", \.playbackVolume, range: 0...1) { "\(Int($0 * 100))%" }, slider("Speed", \.playbackSpeed, range: AudioManager.playbackSpeeds) { String(format: "%.2f×", $0) }], footer: [detail("Playback delay is the wait before listening to a finished take. It does not delay the start of recording. Changing the speed keeps the pitch of your voice.")]))
        return stack
    }
    private func recordings() -> NSStackView {
        let stack = page()
        let recordTitle: String
        let status: String
        if audio.isPreparingToRecord {
            recordTitle = AudioPanelAction.cancel.title
            status = "Starting…"
        } else if audio.isRecording {
            recordTitle = AudioPanelAction.stopAndListen.title
            status = audio.isRecordingPaused ? "Recording paused" : "Recording in progress"
        } else if permissions.microphoneStatus == .denied {
            recordTitle = "Open Microphone Settings"
            status = "Microphone access denied"
        } else {
            recordTitle = "Record"
            status = permissions.microphoneStatus == .granted ? "Ready for your next take" : "Microphone access required"
        }
        let record = button(recordTitle) { [weak self] in
            guard let self else { return }
            if self.audio.isRecording { self.audio.stopRecordingAndPlayback() } else { self.startRecording() }
        }
        let pause = button((audio.isRecordingPaused ? AudioPanelAction.resume : .pause).title) { [weak self] in self?.audio.toggleRecordingPause() }
        pause.isEnabled = audio.isRecording && !audio.isPreparingToRecord
        stack.addArrangedSubview(group("Recording", [row(label(status), pause, record)]))
        let recordingURL = audio.isRecording ? audio.currentRecordingURL : nil
        let takes = audio.recentRecordings().filter { $0.url != recordingURL }
        let loadedTake = audio.playbackURL
        var rows: [NSView] = []
        for take in takes {
            let name = vertical(spacing: 2)
            name.addArrangedSubview(label(take.createdAt.formatted(date: .abbreviated, time: .shortened)))
            name.addArrangedSubview(detail(take.displayName))
            let saveButton = button("Save…") { [weak self] in self?.save(take.url) }
            let deleteButton = button("Delete") { [weak self] in
                self?.audio.deleteRecording(take.url)
                self?.refreshSoon()
            }
            deleteButton.toolTip = "Move this take to the Trash"
            deleteButton.setAccessibilityLabel("Delete take from \(take.createdAt.formatted(date: .abbreviated, time: .shortened))")
            if take.url == loadedTake {
                let player = NSHostingView(rootView: PlaybackIndicatorView(
                    audioManager: audio, libraryWidth: width, onClose: stopPlayback
                ))
                player.widthAnchor.constraint(equalToConstant: width).isActive = true
                player.heightAnchor.constraint(equalToConstant: PanelMetrics.windowSize(for: PanelMetrics.playbackBody).height).isActive = true
                let activeRow = vertical(spacing: 2)
                activeRow.addArrangedSubview(row(name, saveButton, deleteButton))
                activeRow.addArrangedSubview(player)
                rows.append(activeRow)
            } else {
                let play = button(AudioPanelAction.play.title) { [weak self] in self?.audio.play(url: take.url) }
                play.isEnabled = !audio.isRecording
                rows.append(row(name, play, saveButton, deleteButton))
            }
        }
        if rows.isEmpty { rows = [row(detail("No finished takes yet. Record something to listen again or save a copy."))] }
        stack.addArrangedSubview(group("Recent Takes", rows, footer: [detail("Parrot keeps up to 10 recent takes when retention is enabled. Save a copy to keep a take permanently.")]))
        stack.addArrangedSubview(row(label("Recording files"), button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([RecordingStore.directory]) }))
        return stack
    }
    private func permissionPage() -> NSStackView {
        let stack = page()
        let controlTitle = PermissionManager.controlPermissionTitle
        for (title, status, kind) in [("Microphone", permissions.microphoneStatus, "microphone"), (controlTitle, permissions.accessibilityStatus, "accessibility")] {
            let text = label(status.displayText); text.textColor = status.color
            let requestMicrophone = kind == "microphone" && status == .notDetermined
            let action = button(requestMicrophone ? "Allow Microphone" : "Open System Settings") { [weak self] in
                guard let self else { return }
                if requestMicrophone {
                    self.permissions.requestMicrophonePermission { [weak self] _ in self?.refreshSoon() }
                } else {
                    self.permissions.openSystemPreferences(for: kind)
                }
            }
            stack.addArrangedSubview(group(title, [row(label("Access"), text, action)], footer: [detail(kind == "microphone" ? "Required to record your voice. Audio stays on your Mac." : "Required for global recording shortcuts. Status refreshes when you return to Parrot.")]))
        }
        stack.addArrangedSubview(row(label("Try a recording and set up shortcuts"), button("Welcome Setup…", openWelcome)))
        return stack
    }
    private func vertical(spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = spacing; return stack
    }
    private func row(_ views: NSView...) -> NSStackView {
        let stack = NSStackView(); stack.alignment = .centerY; stack.spacing = 10
        stack.distribution = .fill
        for (index, view) in views.enumerated() {
            stack.addArrangedSubview(view)
            if index == 0 && views.count > 1 {
                let spacer = NSView()
                spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
                spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
                stack.addArrangedSubview(spacer)
            }
        }
        stack.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.heightAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true
        return stack
    }
    private func showMessage(_ text: String, in field: NSTextField) {
        field.stringValue = text; field.isHidden = text.isEmpty
        // Collapse a footer whose only notes are empty messages.
        if let notes = field.superview as? NSStackView { notes.isHidden = notes.arrangedSubviews.allSatisfy(\.isHidden) }
    }
    private func page() -> NSStackView { vertical(spacing: 24) }
    // A bold heading, a rounded card of rows split by hairlines, then optional footnotes.
    private func group(_ title: String, _ rows: [NSView], footer: [NSView] = []) -> NSView {
        let section = vertical(spacing: 8)
        let heading = NSStackView(views: [label(title, weight: .semibold)])
        heading.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 0)
        section.addArrangedSubview(heading)
        let box = NSBox(); box.boxType = .custom; box.titlePosition = .noTitle
        box.fillColor = Self.cardColor; box.borderWidth = 0
        box.cornerRadius = 10; box.contentViewMargins = .zero
        let contents = vertical(spacing: 10)
        for (index, view) in rows.enumerated() {
            if index > 0 { contents.addArrangedSubview(divider()) }
            contents.addArrangedSubview(view)
        }
        contents.translatesAutoresizingMaskIntoConstraints = false
        let interior = box.contentView!; interior.addSubview(contents)
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: width + 28),
            contents.widthAnchor.constraint(equalToConstant: width),
            contents.leadingAnchor.constraint(equalTo: interior.leadingAnchor, constant: 14),
            contents.trailingAnchor.constraint(equalTo: interior.trailingAnchor, constant: -14),
            contents.topAnchor.constraint(equalTo: interior.topAnchor, constant: 10),
            contents.bottomAnchor.constraint(equalTo: interior.bottomAnchor, constant: -10)
        ])
        section.addArrangedSubview(box)
        if !footer.isEmpty {
            let notes = vertical(spacing: 4)
            notes.edgeInsets = NSEdgeInsets(top: 2, left: 10, bottom: 0, right: 10)
            footer.forEach { notes.addArrangedSubview($0) }
            section.addArrangedSubview(notes)
        }
        return section
    }
    private func divider() -> NSView {
        let line = NSBox(); line.boxType = .separator
        line.widthAnchor.constraint(equalToConstant: width).isActive = true
        return line
    }
    private func symbol(_ name: String, size: CGFloat) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = .init(pointSize: size, weight: .medium)
        view.contentTintColor = .controlAccentColor
        view.setAccessibilityElement(false)
        return view
    }
    private func valueLabel(_ field: NSTextField) {
        field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular); field.textColor = .secondaryLabelColor
        field.alignment = .right; field.widthAnchor.constraint(equalToConstant: 48).isActive = true
    }
    private func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text); label.font = .systemFont(ofSize: size, weight: weight); return label
    }
    private func detail(_ text: String) -> NSTextField { let label = NSTextField(wrappingLabelWithString: text); styleDetail(label); return label }
    private func styleDetail(_ label: NSTextField) { label.font = .systemFont(ofSize: 12); label.textColor = .secondaryLabelColor; label.preferredMaxLayoutWidth = width + 8 }

}

private final class SettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); translatesAutoresizingMaskIntoConstraints = false }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
private final class SettingsButton: NSButton {
    var pressed: (() -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); target = self; action = #selector(invoke) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func invoke() { pressed?() }
}
private final class SettingsSwitch: NSSwitch {
    var changed: ((Bool) -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); target = self; action = #selector(invoke) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func invoke() { changed?(state == .on) }
}
private final class SettingsSlider: NSSlider {
    var changed: ((Double) -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); target = self; action = #selector(invoke) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func invoke() { changed?(doubleValue) }
}
private final class SettingsPopup: NSPopUpButton {
    var changed: ((Int) -> Void)?
    override init(frame: NSRect, pullsDown: Bool) { super.init(frame: frame, pullsDown: pullsDown); target = self; action = #selector(invoke) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func invoke() { changed?(indexOfSelectedItem) }
}


private struct PanelPreviews: View {
    static let pickerHeight: CGFloat = 26
    @ObservedObject var audio: AudioManager
    let spacing: CGFloat
    @State var paused: Bool
    var onStateChange: (Bool) -> Void

    var body: some View {
        VStack(spacing: spacing) {
            Picker("Preview state", selection: $paused) {
                Text("Active").tag(false)
                Text("Paused").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 180, height: Self.pickerHeight)
            .onChange(of: paused) { _, paused in onStateChange(paused) }
            RecordingIndicatorView(audioManager: audio, preview: true, previewPaused: paused)
                .accessibilityHidden(true)
            PlaybackIndicatorView(audioManager: audio, preview: true, previewPaused: paused)
                .accessibilityHidden(true)
        }
    }
}
