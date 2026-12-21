import CoreGraphics

/// Computes the flags for an injected event so nothing leaks in from the shared `CGEventSource`.
///
/// A shared event source can carry Fn (🌐) after a navigation/function key was posted through it. Text or letter keys
/// that inherit `.maskSecondaryFn` arrive as 🌐D / 🌐E / 🌐F, which macOS / Chromium / Electron treat as menu shortcuts (#67).
enum InjectedKeyFlags {
    static let commandModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]

    /// Flags that are never inherited. Fn, NumPad and Help are restored only for keys that macOS itself marks with them.
    private static let managedFlags: CGEventFlags = commandModifiers.union(
        [.maskAlphaShift, .maskSecondaryFn, .maskNumericPad, .maskHelp]
    )

    private static let helpKeyCode: CGKeyCode = 114
    private static let arrowKeyCodes: Set<CGKeyCode> = [123, 124, 125, 126]

    /// Keys macOS marks with `.maskSecondaryFn`. The Fn key itself (63) is intentionally excluded so it cannot latch Fn.
    private static let fnKeyCodes: Set<CGKeyCode> = arrowKeyCodes.union([
        71, // Keypad Clear / NumLock
        helpKeyCode, 115, 116, 117, 119, 121, // Help/Insert, Home, PageUp, Forward Delete, End, PageDown
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, // F1..F12
        105, 107, 113, 106, 64, 79, 80 // F13..F19
    ])

    /// Keypad `.` `*` `+` `/` `Enter` `-` `=` and `0..9`, plus the arrow keys.
    private static let numericPadKeyCodes: Set<CGKeyCode> = arrowKeyCodes.union([
        65, 67, 69, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92
    ])

    /// Pass `keyCode` only for real key presses. Text, mouse and modifier events must leave it `nil`.
    static func resolve(current: CGEventFlags, modifiers: CGEventFlags, keyCode: CGKeyCode? = nil) -> CGEventFlags {
        current
            .subtracting(managedFlags)
            .union(modifiers.intersection(commandModifiers))
            .union(intrinsicFlags(for: keyCode))
    }

    private static func intrinsicFlags(for keyCode: CGKeyCode?) -> CGEventFlags {
        guard let keyCode else { return [] }
        let fn: CGEventFlags = fnKeyCodes.contains(keyCode) ? .maskSecondaryFn : []
        let numericPad: CGEventFlags = numericPadKeyCodes.contains(keyCode) ? .maskNumericPad : []
        let help: CGEventFlags = keyCode == helpKeyCode ? .maskHelp : []
        return fn.union(numericPad).union(help)
    }
}
