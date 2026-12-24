import CoreGraphics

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
        if heldKey == keyCode || toggledKey == keyCode { return .consume }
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
