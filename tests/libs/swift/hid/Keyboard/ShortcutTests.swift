internal import AppKit
internal import Carbon.HIToolbox
internal import CoreGraphics
internal import CoreHID
internal import CustomDump
internal import Foundation
internal import IOKit.hidsystem
internal import Testing

@testable internal import Keyboard

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [MODIFIERS]

private let anyCommand = CGEventFlags.maskCommand
private let leftCommand = anyCommand.union(CGEventFlags(rawValue: UInt64(NX_DEVICELCMDKEYMASK)))
private let rightCommand = anyCommand.union(CGEventFlags(rawValue: UInt64(NX_DEVICERCMDKEYMASK)))
private let bothCommands = leftCommand.union(rightCommand)
private let rightControl = CGEventFlags.maskControl.union(CGEventFlags(rawValue: UInt64(NX_DEVICERCTLKEYMASK)))

private let requirements: [(held: CGEventFlags, required: CGEventFlags, extras: CGEventFlags?, match: (matched: CGEventFlags, remaining: CGEventFlags, count: Int)?)] = [
    (bothCommands, rightCommand, leftCommand, (rightCommand, leftCommand, 1)), (bothCommands, rightCommand, [], nil), (bothCommands, rightCommand, rightCommand, nil),
    (bothCommands, anyCommand, [], (bothCommands, [], 1)), (bothCommands, bothCommands, [], (bothCommands, [], 2)), (anyCommand, rightCommand, nil, nil),
    ([.maskCommand, .maskShift], anyCommand, [], nil), ([.maskCommand, .maskShift], anyCommand, nil, (anyCommand, .maskShift, 1)), (anyCommand, [], leftCommand, nil),
    (leftCommand, [], anyCommand, ([], leftCommand, 0))
]

private let modifierUsages: [(usage: HIDUsage, flags: CGEventFlags?)] = [
    (.keyboardOrKeypad(.keyboardRightControl), rightControl), (.generic(0x07, 0xE4), rightControl), (.generic(0xFF, 3), .maskSecondaryFn), (.generic(0x07, nil), nil),
    (.keyboardOrKeypad(.keyboardCapsLock), nil), (.keyboardOrKeypad(.keyboardA), nil)
]

// --- [PHYSICAL_KEYS]

private let candidates: [(modifiers: CGEventFlags, count: Int, sides: Int)] = [
    (anyCommand, 1, 0), (rightCommand, 2, 1), (bothCommands, 4, 2), (bothCommands.union(.maskAlphaShift), 8, 2), (CGEventFlags(Modifier.byCode.values), 256, 8)
]

private let projections: [(keys: Set<UInt16>, modifiers: CGEventFlags, shortcut: SystemShortcut?)] = [
    ([UInt16(kVK_Space)], anyCommand, SystemShortcut(keyCode: CGKeyCode(kVK_Space), modifiers: [.command])),
    ([UInt16(kVK_ANSI_Keypad0)], [.maskControl, .maskShift], SystemShortcut(keyCode: CGKeyCode(kVK_ANSI_Keypad0), modifiers: [.control, .shift])),
    ([UInt16(kVK_LeftArrow)], [.maskSecondaryFn, .maskAlphaShift], SystemShortcut(keyCode: CGKeyCode(kVK_LeftArrow), modifiers: [.function], capsLock: true)), ([UInt16(kVK_Space)], rightCommand, nil),
    ([UInt16(kVK_Space), UInt16(kVK_Tab)], anyCommand, nil), ([], anyCommand, nil)
]

private enum Step: Sendable {
    case function(Bool)
    case down(Int)
    case up(Int)
}

private let presses: [(steps: [Step], released: [Int?])] = [
    ([.down(kVK_LeftArrow), .function(true), .up(kVK_Home)], [kVK_LeftArrow]), ([.function(true), .down(kVK_Home), .function(false), .up(kVK_LeftArrow)], [kVK_Home]),
    ([.down(kVK_LeftArrow), .down(kVK_Home), .function(true), .up(kVK_Home), .function(false), .up(kVK_LeftArrow)], [kVK_Home, kVK_LeftArrow]),
    ([.down(kVK_LeftArrow), .down(kVK_LeftArrow), .up(kVK_LeftArrow), .up(kVK_LeftArrow)], [kVK_LeftArrow, nil])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct ShortcutTests {

    // --- [MODIFIERS]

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

    @Test(arguments: requirements) func aRequirementTakesItsOwnSidesAndLeavesTheRest(
        held: CGEventFlags, required: CGEventFlags, extras: CGEventFlags?, match: (matched: CGEventFlags, remaining: CGEventFlags, count: Int)?
    ) {
        let found = held.match(required: required, allowing: extras)
        #expect(found?.matched == match?.matched)
        #expect(found?.remaining == match?.remaining)
        #expect(found?.requiredCount == match?.count)
    }

    @Test(arguments: modifierUsages) func aModifierUsageNamesItsSide(usage: HIDUsage, flags: CGEventFlags?) { #expect(Modifier.flags(for: usage) == flags) }

    // --- [SHORTCUTS]

    @Test func readsAShortcutFromAKeyPressPastItsLockFlags() throws {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Space), keyDown: true))
        event.flags = [.maskCommand, .maskShift, .maskAlphaShift, .maskNumericPad]
        let pressed = try #require(SystemShortcut(event: event))
        expectNoDifference(pressed, SystemShortcut(keyCode: CGKeyCode(kVK_Space), modifiers: [.command, .shift], capsLock: true))
        #expect(SystemShortcut(keyCode: CGKeyCode(kVK_Space), modifiers: [.command, .shift]).matches(pressed))
        #expect(!pressed.matches(SystemShortcut(keyCode: CGKeyCode(kVK_Space), modifiers: [.command, .shift])))
        #expect(!SystemShortcut(keyCode: CGKeyCode(kVK_Space), modifiers: [.command]).matches(pressed))
    }

    @Test(arguments: [(false, []), (true, [Modifier.function])]) func readsFunctionOnAnArrowKeyWhileFunctionIsHeld(held: Bool, modifiers: Set<Modifier>) {
        let pressed = SystemShortcut(keyCode: CGKeyCode(kVK_LeftArrow), flags: [.maskSecondaryFn, .maskNumericPad], functionHeld: held)
        expectNoDifference(pressed, SystemShortcut(keyCode: CGKeyCode(kVK_LeftArrow), modifiers: modifiers))
    }

    @Test(arguments: [(#"{"keyCode":4,"modifiers":["command","option"]}"#, false), (#"{"keyCode":4,"modifiers":["option","command"],"capsLock":true}"#, true)]) func readsAStoredShortcut(
        stored: String, capsLock: Bool
    ) throws { expectNoDifference(try JSONDecoder().decode(SystemShortcut.self, from: Data(stored.utf8)), SystemShortcut(keyCode: 4, modifiers: [.command, .option], capsLock: capsLock)) }

    // --- [PHYSICAL_KEYS]

    @Test(arguments: [kVK_Command, kVK_RightCommand, kVK_CapsLock, kVK_Function, 0xB3, 0xFFFF]) func aModifierOrUnmappedCodeIsNoOrdinaryKey(code: Int) {
        #expect(PhysicalShortcut(keyCodes: [UInt16(code)], modifiers: [.command]) == nil)
        #expect(PhysicalShortcut(SystemShortcut(keyCode: CGKeyCode(code), modifiers: [.command])) == nil)
    }

    @Test(arguments: [[], .capsLock] as [NSEvent.ModifierFlags]) func aChordNeedsAKeyOrAModifierBesideTheLock(modifiers: NSEvent.ModifierFlags) {
        #expect(PhysicalShortcut(keyCodes: [], modifiers: modifiers) == nil)
    }

    @Test(arguments: projections) func onlyOneKeyWithUnsidedModifiersIsASystemShortcut(keys: Set<UInt16>, modifiers: CGEventFlags, shortcut: SystemShortcut?) throws {
        let physical = try #require(PhysicalShortcut(keyCodes: keys, modifiers: NSEvent.ModifierFlags(modifiers)))
        expectNoDifference(physical.systemShortcut, shortcut)
    }

    @Test(arguments: candidates) func aHeldChordOffersItselfWithEachSideAndLockLeftOut(modifiers: CGEventFlags, count: Int, sides: Int) throws {
        let held = try #require(PhysicalShortcut(keyCodes: [], modifiers: NSEvent.ModifierFlags(modifiers)))
        let offered = Set(held.matchModifiers.map(\.rawValue))
        #expect(offered.count == count)
        #expect(offered.contains(held.modifiers.rawValue))
        #expect(held.specificity == sides)
    }

    @Test(arguments: presses) private func aReleaseEndsTheKeyThatWentDown(steps: [Step], released: [Int?]) {
        var keys = PhysicalKeys(modifiers: [])
        let ended = steps.compactMap { step -> UInt16?? in
            switch step {
            case .function(let isHeld):
                keys.updateModifiers(keyCode: UInt16(kVK_Function), flags: isHeld ? .function : [], isFlagsChanged: true)
                return nil
            case .down(let code):
                keys.press(UInt16(code))
                return nil
            case .up(let code): return .some(keys.release(UInt16(code)))
            }
        }
        expectNoDifference(ended, released.map { code in code.map { code in UInt16(code) } })
        expectNoDifference(keys.keyCodes, [])
    }

    @Test func aSecondSideGainsItsOwnBitAndLeavesTheFirstHeld() {
        let (left, right, both) = (NSEvent.ModifierFlags(leftCommand), NSEvent.ModifierFlags(rightCommand), NSEvent.ModifierFlags(bothCommands))
        var keys = PhysicalKeys(modifiers: left)
        #expect(keys.updateModifiers(keyCode: UInt16(kVK_RightCommand), flags: both, isFlagsChanged: true) == right.subtracting(.command))
        #expect(keys.modifiers == both)
        #expect(keys.updateModifiers(keyCode: UInt16(kVK_RightCommand), flags: left, isFlagsChanged: true) == [])
        #expect(keys.modifiers == left)
    }

    // --- [SYSTEM]

    @Test func listsTheShortcutsTheSystemHasEnabled() throws {
        let entry = { (enabled: Bool, code: Int?, modifiers: Int?) -> [String: Any] in
            let fields: [String: Any?] = [kHISymbolicHotKeyEnabled: enabled, kHISymbolicHotKeyCode: code.map(NSNumber.init(value:)), kHISymbolicHotKeyModifiers: modifiers]
            return fields.compactMapValues { field in field }
        }
        let readable = [entry(true, kVK_Tab, cmdKey), entry(false, nil, nil)]
        expectNoDifference(try SystemShortcut.reserved(in: readable as CFArray), [SystemShortcut(keyCode: CGKeyCode(kVK_Tab), modifiers: [.command])])
        #expect(throws: KeyboardError.symbolicHotKeys(Int32(paramErr))) { try SystemShortcut.reserved(in: (readable + [entry(true, nil, shiftKey)]) as CFArray) }
        #expect(throws: KeyboardError.symbolicHotKeys(Int32(paramErr))) { try SystemShortcut.reserved(in: ["unreadable"] as CFArray) }
    }

    @Test(arguments: [true, false]) @MainActor func eachSuspensionReleasesItsOwnRequestOnce(strongerFirst: Bool) {
        var (requests, releases) = ([UInt32](), 0)
        let suspend = { @MainActor (includesAccessibility: Bool) -> SystemShortcut.Suspension in
            SystemShortcut.Suspension(includesAccessibility: includesAccessibility) { mode in
                requests.append(mode)
                return {
                    releases += 1
                    requests.removeAll { request in request == mode }
                }
            }
        }
        let (stronger, weaker) = (UInt32(kHIHotKeyModeAllDisabled), UInt32(kHIHotKeyModeAllDisabledExceptUniversalAccess))
        let (strong, weak) = (suspend(true), suspend(false))
        #expect(requests == [stronger, weaker])
        let (first, second) = strongerFirst ? (strong, weak) : (weak, strong)
        first.cancel()
        first.cancel()
        #expect(requests == [strongerFirst ? weaker : stronger])
        #expect(!first.hasRequest)
        second.cancel()
        withExtendedLifetime(suspend(false)) { #expect(requests == [weaker]) }
        #expect(requests == [])
        #expect(releases == 3)
    }

    @Test @MainActor func aRefusedSuspensionHoldsNoRequest() { #expect(!SystemShortcut.Suspension(includesAccessibility: false) { _ in nil }.hasRequest) }
}
