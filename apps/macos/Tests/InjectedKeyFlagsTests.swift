import CoreGraphics
import Foundation

// Regression test for Issue #67: injected text and letter keys must never inherit Fn (🌐) from the shared event source,
// otherwise macOS / Chromium / Electron treat `d`, `e`, `f` as 🌐D / 🌐E / 🌐F menu shortcuts.
// Events are only constructed, never posted, so no Accessibility permission is needed.
//
// Run: ./scripts/test-injected-key-flags.sh

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct InjectedKeyFlagsTests {
    private static let functionKeyCode: CGKeyCode = 63
    private static let keyClassFlags: CGEventFlags = [.maskSecondaryFn, .maskNumericPad, .maskHelp]

    private static func freshFlags(_ keyCode: CGKeyCode, isDown: Bool) -> CGEventFlags {
        let source = CGEventSource(stateID: .privateState)
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) else {
            fputs("FAIL: cannot create event for keyCode \(keyCode)\n", stderr)
            exit(1)
        }
        return event.flags
    }

    static func main() {
        let latched: CGEventFlags = [
            .maskSecondaryFn, .maskNumericPad, .maskHelp, .maskCommand, .maskShift, .maskAlphaShift, .maskNonCoalesced
        ]

        // 1. Text, mouse and modifier events (no keyCode) drop everything inherited from the source.
        let text = InjectedKeyFlags.resolve(current: latched, modifiers: [])
        check(text == .maskNonCoalesced, "text must drop inherited Fn / NumPad / Help / modifiers, got \(text.rawValue)")

        // 2. Requested modifiers are applied; Fn is never accepted as a requested modifier.
        let paste = InjectedKeyFlags.resolve(current: latched, modifiers: [.maskCommand, .maskSecondaryFn])
        check(paste == [.maskNonCoalesced, .maskCommand], "paste must carry Command only, got \(paste.rawValue)")

        // 3. Every key keeps exactly the Fn / NumPad / Help flags macOS itself assigns, even from a latched source.
        for keyCode in CGKeyCode(0)..<128 where keyCode != functionKeyCode {
            for isDown in [true, false] {
                let fresh = freshFlags(keyCode, isDown: isDown)
                let expected = fresh.intersection(keyClassFlags)
                for current in [fresh, fresh.union(latched)] {
                    let resolved = InjectedKeyFlags.resolve(current: current, modifiers: [.maskShift], keyCode: keyCode)
                    check(
                        resolved.intersection(keyClassFlags) == expected,
                        "keyCode \(keyCode) down=\(isDown): expected \(expected.rawValue), got \(resolved.rawValue)"
                    )
                    check(
                        resolved.intersection(InjectedKeyFlags.commandModifiers) == .maskShift,
                        "keyCode \(keyCode) must carry the requested modifiers only"
                    )
                }
            }
        }

        // 4. The Fn key itself must not be able to latch Fn.
        let fn = InjectedKeyFlags.resolve(current: latched, modifiers: [], keyCode: functionKeyCode)
        check(!fn.contains(.maskSecondaryFn), "Fn key must not carry Fn")

        print("PASS InjectedKeyFlagsTests")
    }
}
