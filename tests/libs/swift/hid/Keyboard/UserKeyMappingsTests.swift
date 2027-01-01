internal import CoreHID
internal import CustomDump
internal import Foundation
internal import IOKit.hid
internal import TestSupport
internal import Testing

@testable internal import HIDDevices
@testable internal import Keyboard

// --- [FIXTURES] ------------------------------------------------------------------------

private let (capsLock, escape) = (HIDUsage.keyboardOrKeypad(.keyboardCapsLock), HIDUsage.keyboardOrKeypad(.keyboardEscape))
private let (f18, f19, rightControl) = (HIDUsage.keyboardOrKeypad(.keyboardF18), HIDUsage.keyboardOrKeypad(.keyboardF19), HIDUsage.keyboardOrKeypad(.keyboardRightControl))
private let keyboardPage = HIDUsage(page: HIDUsage.KeyboardOrKeypadUsage.page, usage: nil)

// --- [ROWS]

private struct Row: Sendable {
    let source: UInt64
    let destination: UInt64?
    var extra: String?

    var entry: NSDictionary {
        let fields: [String: Any?] = [kIOHIDKeyboardModifierMappingSrcKey: source, kIOHIDKeyboardModifierMappingDstKey: destination, "Extra": extra]
        return fields.compactMapValues(\.self) as NSDictionary
    }
}

private let original = Row(source: 0x7_0000_0039, destination: 0x7_0000_0029)
private let kept = Row(source: 0x7_0000_00E4, destination: 0x7_0000_006E, extra: "keep")
private let installed = Row(source: 0x7_0000_0039, destination: 0x7_0000_006D)
private let stray = Row(source: 0x7_0000_006D, destination: 0x7_0000_0029)

// --- [EDITS]

private let (before, after) = ([original, kept, kept], [kept, kept, installed])
private let unchanged = [capsLock: UserKeyMappings.Change(expected: [escape], replacement: [escape]), f19: .init(expected: [], replacement: [])]
private let unmapped = [capsLock: UserKeyMappings.Change(expected: [], replacement: [f18])]

private struct Edit: Sendable {
    var changes = [capsLock: UserKeyMappings.Change(expected: [escape], replacement: [f18])]
    var allowsUnset = false
    let reads: [[Row]?]
    var isAccepted = true
    let outcome: Result<[HIDUsage: [HIDUsage]], KeyboardError>
    var written: [[Row]] = []
}

private let edits = [
    Edit(reads: [before, before, after], outcome: .success([capsLock: [escape]]), written: [after]),
    Edit(changes: [capsLock: .init(replacement: [f18])], reads: [before, before, after], outcome: .success([capsLock: [escape]]), written: [after]),
    Edit(changes: unchanged, reads: [before, before], outcome: .success([capsLock: [escape], f19: []])),
    Edit(changes: unmapped, allowsUnset: true, reads: [nil, nil, [installed]], outcome: .success([capsLock: []]), written: [[installed]]),
    Edit(changes: unmapped, reads: [nil], outcome: .failure(.mappingUnavailable)), Edit(changes: unmapped, allowsUnset: true, reads: [nil, []], outcome: .failure(.mappingConflict(nil))),
    Edit(changes: unmapped, allowsUnset: true, reads: [[], nil], outcome: .failure(.mappingConflict(nil))), Edit(changes: unmapped, reads: [before], outcome: .failure(.mappingConflict(capsLock))),
    Edit(changes: [capsLock: .init(replacement: [keyboardPage])], reads: [before], outcome: .failure(.malformedMapping(keyboardPage))),
    Edit(reads: [[Row(source: 0x7_0000_0039, destination: nil)]], outcome: .failure(.malformedMapping(capsLock))), Edit(reads: [before, before + [stray]], outcome: .failure(.mappingConflict(f18))),
    Edit(reads: [before, [original, Row(source: 0x7_0000_00E4, destination: 0x7_0000_006E, extra: "edit"), kept]], outcome: .failure(.mappingConflict(rightControl))),
    Edit(reads: [before, before], isAccepted: false, outcome: .failure(.mappingRefused), written: [after]),
    Edit(reads: [before, before, nil], outcome: .failure(.mappingReadback(previous: [capsLock: [escape]], cause: .mappingUnavailable)), written: [after]),
    Edit(reads: [before, before, after + [stray]], outcome: .failure(.mappingReadback(previous: [capsLock: [escape]], cause: .mappingConflict(f18))), written: [after])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct UserKeyMappingsTests {
    @Test(arguments: edits) private func anEditWritesOnceOverTheRowsItReadTwice(edit: Edit) {
        var (reads, hooks, written) = (edit.reads[...], 0, [[NSDictionary]]())
        let outcome = Result { () throws(KeyboardError) in
            try UserKeyMappings.apply(
                edit.changes, allowingUnset: edit.allowsUnset, read: { (reads.popFirst() ?? nil)?.map(\.entry) }, beforeWrite: { hooks += 1 },
                write: { rows in
                    written.append(rows as? [NSDictionary] ?? [])
                    return edit.isAccepted
                })
        }
        expectNoDifference(outcome, edit.outcome)
        expectNoDifference(written, edit.written.map { rows in rows.map(\.entry) })
        expectNoDifference(hooks, written.count)
        expectNoDifference(reads.count, 0)
    }

    @Test func thePreviousDestinationsUndoAnEditInOrder() throws {
        let ordered = [kept, kept, original].map(\.entry)
        var entries = ordered
        let apply = { (destinations: [HIDUsage: [HIDUsage]]) throws(KeyboardError) in
            try UserKeyMappings.apply(
                destinations.mapValues { usages in UserKeyMappings.Change(replacement: usages) }, allowingUnset: false, read: { entries }, beforeWrite: {},
                write: { rows in
                    entries = rows as? [NSDictionary] ?? []
                    return true
                })
        }
        let previous = try apply([capsLock: [f18], f19: [escape]])
        expectNoDifference(try UserKeyMappings.destinations(of: [capsLock, f19, rightControl], in: entries), [capsLock: [f18], f19: [escape], rightControl: [f19, f19]])
        _ = try apply(previous)
        expectNoDifference(entries, ordered)
    }

    @Test(arguments: [capsLock, .generic(0x07, 0x39)]) func aSourceIsFoundUnderEitherSpelling(source: HIDUsage) throws {
        expectNoDifference(try UserKeyMappings.destinations(of: [source], in: before.map(\.entry))[capsLock], [escape])
    }

    @Test(arguments: [(0x7_0000_0039, capsLock), (0x1_0007_0000_0039, nil), (0x7_0001_0039, nil)] as [(UInt64, HIDUsage?)]) func aPackedUsageNeedsBothHalvesToFit(mapping: UInt64, usage: HIDUsage?) {
        expectNoDifference(HIDUsage(mapping: mapping), usage)
    }

    @Test(.timeLimit(.minutes(1))) func arrivalsReportEachMatchThenTheFailureWithoutOpening() async throws {
        let discovery = HIDDiscovery(registry: HIDDiscovery.Registry())
        let opened = Recorded<HIDConnection.ID>()
        var arrivals = UserKeyMappings.arrivals(from: discovery).makeAsyncIterator()
        func match() {
            discovery.watch.match(.reportCollection(.init(vendorID: 1, productID: 2)), deviceID: 77) { connection throws(DeviceError) in
                opened.append(connection.id)
                throw .openFailed
            }
        }
        match()
        let first = try await arrivals.next() != nil
        expectNoDifference(discovery.revision, 1)
        discovery.watch.remove(deviceID: 77)
        match()
        expectNoDifference(discovery.revision, 3)
        discovery.watch.finish(DeviceError.inputLost)
        expectNoDifference(discovery.revision, nil)
        let next = try await arrivals.next() != nil
        expectNoDifference([first, next], [true, true])
        await #expect(throws: DeviceError.inputLost) { try await arrivals.next() }
        expectNoDifference(opened.elements, [])
    }
}
