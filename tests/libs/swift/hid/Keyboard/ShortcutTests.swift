internal import Carbon.HIToolbox
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import IOKit.hidsystem
internal import Testing

@testable internal import Keyboard

// --- [TESTS] ---------------------------------------------------------------------------

struct ShortcutTests {
    @Test(arguments: [
        (Modifier.command, CGEventFlags.maskCommand, (kVK_Command, NX_DEVICELCMDKEYMASK), (kVK_RightCommand, NX_DEVICERCMDKEYMASK), [cmdKey]),
        (.shift, .maskShift, (kVK_Shift, NX_DEVICELSHIFTKEYMASK), (kVK_RightShift, NX_DEVICERSHIFTKEYMASK), [shiftKey, rightShiftKey]),
        (.option, .maskAlternate, (kVK_Option, NX_DEVICELALTKEYMASK), (kVK_RightOption, NX_DEVICERALTKEYMASK), [optionKey, rightOptionKey]),
        (.control, .maskControl, (kVK_Control, NX_DEVICELCTLKEYMASK), (kVK_RightControl, NX_DEVICERCTLKEYMASK), [controlKey, rightControlKey])
    ]) func tellsTheSidesOfAModifierApart(modifier: Modifier, flag: CGEventFlags, left: (Int, Int32), right: (Int, Int32), carbon: [Int]) throws {
        let sided = { (key: (Int, Int32)) in (CGKeyCode(key.0), flag.union(CGEventFlags(rawValue: UInt64(key.1)))) }
        #expect(modifier.key == sided(left))
        #expect(try #require(modifier.rightKey) == sided(right))
        expectNoDifference(carbon.map { bit in CGEventFlags(carbon: bit).modifiers }, carbon.map { _ in [modifier] })
        expectNoDifference(CGEventFlags([modifier]).carbon, UInt32(carbon[0]))
    }

    @Test func readsAShortcutFromAKeyPressPastItsLockFlags() throws {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Space), keyDown: true))
        event.flags = [.maskCommand, .maskShift, .maskAlphaShift, .maskNumericPad]
        let pressed = try #require(SystemShortcut(event: event))
        expectNoDifference(pressed, SystemShortcut(keyCode: CGKeyCode(kVK_Space), modifiers: [.command, .shift], capsLock: true))
        #expect(SystemShortcut(keyCode: CGKeyCode(kVK_Space), modifiers: [.command, .shift]).matches(pressed))
        #expect(!SystemShortcut(keyCode: CGKeyCode(kVK_Space), modifiers: [.command]).matches(pressed))
    }

    @Test(arguments: [(false, []), (true, [Modifier.function])]) func readsFunctionOnAnArrowKeyWhileFunctionIsHeld(held: Bool, modifiers: Set<Modifier>) {
        let pressed = SystemShortcut(keyCode: CGKeyCode(kVK_LeftArrow), flags: [.maskSecondaryFn, .maskNumericPad], functionHeld: held)
        expectNoDifference(pressed, SystemShortcut(keyCode: CGKeyCode(kVK_LeftArrow), modifiers: modifiers))
    }

    @Test(arguments: [(#"{"keyCode":4,"modifiers":["command","option"]}"#, false), (#"{"keyCode":4,"modifiers":["option","command"],"capsLock":true}"#, true)]) func readsAStoredShortcut(
        stored: String, capsLock: Bool
    ) throws { expectNoDifference(try JSONDecoder().decode(SystemShortcut.self, from: Data(stored.utf8)), SystemShortcut(keyCode: 4, modifiers: [.command, .option], capsLock: capsLock)) }

    @Test func listsTheShortcutsTheSystemHasEnabled() throws {
        let entry = { (enabled: Bool, code: Int?, modifiers: Int?) -> [String: Any] in
            let fields: [String: Any?] = [kHISymbolicHotKeyEnabled: enabled, kHISymbolicHotKeyCode: code.map(NSNumber.init(value:)), kHISymbolicHotKeyModifiers: modifiers]
            return fields.compactMapValues { field in field }
        }
        let readable = [entry(true, kVK_Tab, cmdKey), entry(false, nil, nil)]
        expectNoDifference(try SystemShortcut.reserved(in: readable as CFArray), [SystemShortcut(keyCode: CGKeyCode(kVK_Tab), modifiers: [.command])])
        #expect(throws: KeyboardError.self) { try SystemShortcut.reserved(in: (readable + [entry(true, nil, shiftKey)]) as CFArray) }
        #expect(throws: KeyboardError.self) { try SystemShortcut.reserved(in: ["unreadable"] as CFArray) }
    }

    @Test @MainActor func aReaderThatFellBehindFindsEveryPressAndOneRepeat() {
        let (queue, first, second) = (GlobalHotKey.EventQueue(), SystemShortcut(keyCode: 4), SystemShortcut(keyCode: 5))
        let event = { (shortcut: SystemShortcut, phase: GlobalHotKey.Phase) in GlobalHotKey.Event(trigger: .shortcut(shortcut), phase: phase) }
        queue.add(event(first, .pressed))
        queue.add(event(second, .pressed))
        (0..<1_000).forEach { _ in [first, second].forEach { shortcut in queue.add(event(shortcut, .repeated)) } }
        queue.add(event(first, .released))
        expectNoDifference(queue.drain(), [event(first, .pressed), event(second, .pressed), event(first, .repeated), event(second, .repeated), event(first, .released)])
        expectNoDifference(queue.drain(), [])
    }

    @Test(.timeLimit(.minutes(1))) func eventsOfNoHotKeyEnd() async throws {
        var events = try await GlobalHotKey.events(for: []).makeAsyncIterator()
        let first = await events.next(isolation: #isolation)
        expectNoDifference(first, nil)
    }

    @Test @MainActor func hotKeysStaySuspendedUntilEverySuspensionEnds() {
        withExtendedLifetime(GlobalHotKey.Suspension()) {
            withExtendedLifetime(GlobalHotKey.Suspension()) { #expect(GlobalHotKey.isSuspended) }
            #expect(GlobalHotKey.isSuspended)
            #expect(!GlobalHotKey.acceptsInput)
        }
        #expect(!GlobalHotKey.isSuspended)
        #expect(GlobalHotKey.acceptsInput)
    }

    @Test @MainActor func systemShortcutsReturnWithTheLastSuspension() {
        let modes = { (suspensions: [SystemShortcut.Suspension]) in withExtendedLifetime(suspensions) { Int(GetSymbolicHotKeyMode()) } }
        expectNoDifference(modes([]), kHIHotKeyModeAllEnabled)
        expectNoDifference(modes([SystemShortcut.Suspension()]), kHIHotKeyModeAllDisabledExceptUniversalAccess)
        expectNoDifference(modes([SystemShortcut.Suspension(), SystemShortcut.Suspension(includesAccessibility: true)]), kHIHotKeyModeAllDisabled)
        expectNoDifference(modes([]), kHIHotKeyModeAllEnabled)
    }
}
