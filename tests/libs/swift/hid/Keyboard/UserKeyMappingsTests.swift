internal import CasePathsCore
internal import CoreHID
internal import CustomDump
internal import Foundation
internal import IOKit.hid
internal import Testing

@testable internal import Keyboard

// --- [FIXTURES] ------------------------------------------------------------------------

private let (capsLock, escape, f18, f19, rightControl): (HIDUsage, HIDUsage, HIDUsage, HIDUsage, HIDUsage) = (
    .keyboardOrKeypad(.keyboardCapsLock), .keyboardOrKeypad(.keyboardEscape), .keyboardOrKeypad(.keyboardF18), .keyboardOrKeypad(.keyboardF19), .keyboardOrKeypad(.keyboardRightControl)
)

private func entry(_ source: UInt64, _ destination: UInt64?) -> NSDictionary {
    [kIOHIDKeyboardModifierMappingSrcKey: source, kIOHIDKeyboardModifierMappingDstKey: destination].compactMapValues(\.self) as NSDictionary
}

// --- [TESTS] ---------------------------------------------------------------------------

struct UserKeyMappingsTests {
    private let mapped = [entry(0x7_0000_0039, 0x7_0000_0029), entry(0x7_0000_00E4, 0x7_0000_006E)]

    @Test func replacesTheEntriesOfAChangedKeyAlone() throws {
        let edited = try UserKeyMappings.entries(mapped, applying: [capsLock: .init(expected: [escape], replacement: [f18])])
        expectNoDifference(edited, [entry(0x7_0000_00E4, 0x7_0000_006E), entry(0x7_0000_0039, 0x7_0000_006D)])
    }

    @Test func refusesToReplaceAMappingAnotherWriterChanged() throws {
        let refusal = try #require(throws: KeyboardError.self) { try UserKeyMappings.entries(mapped, applying: [capsLock: .init(expected: [], replacement: [f18])]) }
        expectNoDifference(refusal[case: \.mappingConflict], capsLock)
    }

    @Test func refusesAnEntryWithNoDestinationWhereItsKeyIsRead() throws {
        let entries = [entry(0x7_0000_0039, nil)] + mapped.dropFirst()
        let refusal = try #require(throws: KeyboardError.self) { try UserKeyMappings.destinations(of: [capsLock], in: entries) }
        expectNoDifference(refusal[case: \.malformedMapping], capsLock)
        expectNoDifference(try UserKeyMappings.destinations(of: [rightControl], in: entries), [rightControl: [f19]])
    }

    @Test func whatAChangeReturnsUndoesIt() throws {
        var entries = mapped
        let apply = { (destinations: [HIDUsage: [HIDUsage]]) throws(KeyboardError) in
            try UserKeyMappings.apply(
                destinations.mapValues { usages in UserKeyMappings.Change(replacement: usages) }, read: { () throws(KeyboardError) in entries },
                write: { edited in
                    entries = edited
                    return true
                })
        }
        let previous = try apply([capsLock: [f18], f19: [escape]])
        expectNoDifference(try UserKeyMappings.destinations(of: [capsLock, f19], in: entries), [capsLock: [f18], f19: [escape]])
        _ = try apply(previous)
        expectNoDifference(Set(entries), Set(mapped))
    }

    @Test func tellsAnotherWritersChangeFromARefusal() throws {
        let changes = [capsLock: UserKeyMappings.Change(expected: [escape], replacement: [f18])]
        let foreign = [entry(0x7_0000_0004, 0x7_0000_0005)]
        let outcome = { (reads: [[NSDictionary]], accepted: Bool) in
            var (remaining, written) = (reads[...], [[NSDictionary]]())
            let result = Result { () throws(KeyboardError) in
                try UserKeyMappings.apply(
                    changes, read: { remaining.removeFirst() },
                    write: { entries in
                        written.append(entries)
                        return accepted
                    })
            }
            return (result: result, written: written)
        }
        let edited = try UserKeyMappings.entries(mapped, applying: changes)
        let (applied, before) = (outcome([mapped, mapped, edited], true), outcome([mapped, mapped + foreign], true))
        expectNoDifference(try applied.result.get(), [capsLock: [escape]])
        expectNoDifference(applied.written, [edited])
        expectNoDifference(#expect(throws: KeyboardError.self) { try before.result.get() }?[case: \.mappingConflict], HIDUsage(mapping: 0x7_0000_0004))
        expectNoDifference(before.written, [])
        expectNoDifference(#expect(throws: KeyboardError.self) { try outcome([mapped, mapped, mapped], true).result.get() }?.is(\.mappingConflict), true)
        expectNoDifference(#expect(throws: KeyboardError.self) { try outcome([mapped, mapped], false).result.get() }?.is(\.mappingRefused), true)
    }

    @Test(arguments: [UInt64(0x7_0000_0039), 0x1_0007_0000_0039, 0x7_0001_0039]) func readsAUsageWhosePageAndIdentifierFit(mapping: UInt64) {
        expectNoDifference(HIDUsage(mapping: mapping), mapping == capsLock.mapping ? capsLock : nil)
    }
}
