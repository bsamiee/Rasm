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
    @Test(arguments: [UInt64(0x7_0000_0039), 0x1_0007_0000_0039, 0x7_0001_0039]) func readsAUsageWhosePageAndIdentifierFit(mapping: UInt64) {
        expectNoDifference(HIDUsage(mapping: mapping), mapping == capsLock.mapping ? capsLock : nil)
    }
}
