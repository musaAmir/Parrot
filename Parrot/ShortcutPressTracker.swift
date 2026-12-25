import CoreGraphics
import Foundation

struct KeyBinding: Equatable {
    var keyCode: UInt16
    var flags: CGEventFlags
    var isEnabled: Bool

    func matches(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        isEnabled && keyCode == self.keyCode && flags == self.flags
    }

    /// Shift alone types capital letters, so a shortcut needs another modifier too,
    /// unless it is a function key. Otherwise ⇧A would swallow every capital A.
    static func isAllowed(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        if !flags.isDisjoint(with: [.maskCommand, .maskAlternate, .maskControl]) { return true }
        return flags.contains(.maskShift) && functionKeys.contains(keyCode)
    }

    private static let functionKeys: Set<UInt16> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
    ]

    static let disabled = KeyBinding(keyCode: 0, flags: [], isEnabled: false)
}

/// A key-up belongs to the shortcut that consumed its key-down, even if the
/// user released a modifier or edited the binding in the meantime.
struct ShortcutPressTracker {
    enum Action { case holdDown, holdUp, toggleDown, toggleUp, consume }
    private var heldKey: UInt16?
    private var toggledKey: UInt16?

    mutating func handle(keyCode: UInt16, flags: CGEventFlags, isDown: Bool,
                         isRepeat: Bool, hold: KeyBinding, toggle: KeyBinding) -> Action? {
        if !isDown {
            if heldKey == keyCode { heldKey = nil; return .holdUp }
            if toggledKey == keyCode { toggledKey = nil; return .toggleUp }
            return nil
        }
        if heldKey == keyCode || toggledKey == keyCode {
            // A fresh shortcut press means macOS never delivered the last key-up,
            // e.g. while the event tap was disabled. Do not swallow the new press.
            guard !isRepeat, hold.matches(keyCode: keyCode, flags: flags)
                || toggle.matches(keyCode: keyCode, flags: flags) else { return .consume }
            if heldKey == keyCode { heldKey = nil }
            if toggledKey == keyCode { toggledKey = nil }
        }
        guard !isRepeat else { return nil }
        if hold.matches(keyCode: keyCode, flags: flags) {
            heldKey = keyCode
            return .holdDown
        }
        if toggle.matches(keyCode: keyCode, flags: flags) {
            toggledKey = keyCode
            return .toggleDown
        }
        return nil
    }

    /// macOS drops key events while it has the event tap switched off. Finish any
    /// press whose release was missed, or a held recording runs to its time limit.
    mutating func releaseMissedKeys(isDown: (UInt16) -> Bool) -> [Action] {
        var actions: [Action] = []
        if let key = heldKey, !isDown(key) { heldKey = nil; actions.append(.holdUp) }
        if let key = toggledKey, !isDown(key) { toggledKey = nil; actions.append(.toggleUp) }
        return actions
    }

    mutating func reset() { heldKey = nil; toggledKey = nil }
}

/// Turns shortcut presses into starting and stopping a take.
@MainActor final class ShortcutActionRouter {
    private let toggleHoldThreshold: TimeInterval
    private let isRecording: () -> Bool
    private let start: () -> Void
    private let stop: () -> Void
    private var toggleHoldTimer: Timer?
    private var toggleIsInHoldMode = false

    /// A tap starts/stops recording; holding past `toggleHoldThreshold` instead
    /// behaves like the hold shortcut, so a long press never leaves a recording
    /// running by accident.
    init(toggleHoldThreshold: TimeInterval = 1.5, isRecording: @escaping () -> Bool,
         start: @escaping () -> Void, stop: @escaping () -> Void) {
        self.toggleHoldThreshold = toggleHoldThreshold
        self.isRecording = isRecording
        self.start = start
        self.stop = stop
    }

    func perform(_ action: ShortcutPressTracker.Action) {
        switch action {
        case .holdDown:
            // The hold shortcut owns this take. If the toggle key-up was lost, its
            // timer would otherwise start recording again after the hold ends.
            cancelTogglePress()
            start()
        case .holdUp: stop()
        case .toggleDown: beginTogglePress()
        case .toggleUp: endTogglePress()
        case .consume: break
        }
    }

    func cancelTogglePress() {
        toggleHoldTimer?.invalidate()
        toggleHoldTimer = nil
    }

    private func beginTogglePress() {
        toggleIsInHoldMode = false
        toggleHoldTimer?.invalidate()
        let timer = Timer(timeInterval: toggleHoldThreshold, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Log.shortcuts.debug("Toggle shortcut held past threshold - switching to hold mode")
                self.toggleIsInHoldMode = true
                self.start()
            }
        }
        // Common modes, so it also fires while a save panel or menu is open.
        RunLoop.main.add(timer, forMode: .common)
        toggleHoldTimer = timer
    }

    private func endTogglePress() {
        guard toggleHoldTimer != nil else { return } // A hold press took over.
        cancelTogglePress()
        if toggleIsInHoldMode {
            stop()
            toggleIsInHoldMode = false
        } else if isRecording() {
            stop()
        } else {
            start()
        }
    }
}
