internal import AppKit
internal import CustomDump
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

enum TableDamage: CaseIterable {
    case replaced
    case shrunk
    case continued
    case locked

    var refusal: AutomationError {
        switch self {
        case .replaced, .shrunk: .system(.staleNFSFileHandle)
        case .continued: .system(.resourceBusy)
        case .locked: .system(.wouldBlock)
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct LocatorTableTests {
    private let url: URL
    private let file = Self.locator("file")
    private let edit = Self.locator("edit")
    private let view = Self.locator("view")

    init() throws { url = try TemporaryFolder.current.url.appending(components: "tables", "42@1700000000") }

    private var stored: [Locator] { Array(LocatorTable(at: url).locators) }
    private var lines: Int { get throws { try Data(contentsOf: url).count { byte in byte == UInt8(ascii: "\n") } } }

    private static func locator(_ label: String) -> Locator { Locator(steps: [Locator.Step(role: .element(.button), key: .label(value: label))]) }

    // --- [SAVING]

    @Test func keepsEachReferenceForTheNextReaderOnceSaved() throws {
        var table = LocatorTable(at: url)
        expectNoDifference(table.intern(view), 0)
        expectNoDifference(stored, [])
        try table.save()
        expectNoDifference([table.intern(edit), table.intern(view)], [1, 0])
        try table.save()
        try table.save()
        expectNoDifference(stored, [view, edit])
        expectNoDifference(try lines, 2)
    }

    @Test(arguments: ["[{\"key\":", "[{\"key\":\n[]\n"]) func readsTheLinesBeforeADamagedOneAndWritesOnFromThere(damage: String) throws {
        var table = LocatorTable(at: url)
        _ = table.intern(view)
        try table.save()
        try (Data(contentsOf: url) + Data(damage.utf8)).write(to: url)
        var repaired = LocatorTable(at: url)
        expectNoDifference(repaired.intern(edit), 1)
        try repaired.save()
        expectNoDifference(stored, [view, edit])
    }

    @Test func aTableWithNoPlaceForItsFileStillNamesItsReferences() throws {
        try Data().write(to: url.deletingLastPathComponent())
        var table = LocatorTable(at: url)
        expectNoDifference(table.intern(file), 0)
        #expect(throws: AutomationError.self) { try table.save() }
        expectNoDifference(table.intern(file), 0)
    }

    // --- [WRITERS]

    @Test func aShortReadAfterSizingNeverAdoptsOrRewritesAPartialRecord() throws(any Error) {
        var waiting = LocatorTable(at: url)
        _ = waiting.intern(file)
        _ = waiting.intern(edit)
        var writer = LocatorTable(at: url)
        _ = writer.intern(file)
        try writer.save()
        let written = try Data(contentsOf: url)
        #expect(throws: AutomationError.system(.ioError)) { try waiting.save { descriptor, offset, length throws(Errno) in try descriptor.readData(fromAbsoluteOffset: offset, length: length - 1) } }
        expectNoDifference(try Data(contentsOf: url), written)
        expectNoDifference(Array(waiting.locators), [file, edit])
        try waiting.save()
        expectNoDifference(stored, [file, edit])
    }

    @Test func twoWritersThatAgreeStoreEachReferenceOnce() throws {
        var first = LocatorTable(at: url)
        var second = LocatorTable(at: url)
        [file, edit].forEach { locator in _ = first.intern(locator) }
        [file, edit, view].forEach { locator in _ = second.intern(locator) }
        try first.save()
        try second.save()
        expectNoDifference(stored, [file, edit, view])
        expectNoDifference(try lines, 3)
    }

    @Test(arguments: TableDamage.allCases) func aTableChangedUnderneathRefusesToSaveAndKeepsItsOwnReferences(damage: TableDamage) throws {
        var table = LocatorTable(at: url)
        _ = table.intern(file)
        try table.save()
        _ = table.intern(view)
        let other = OwnedFileDescriptor(try FileDescriptor.open(url.localPath, .readWrite, options: [.closeOnExec]))
        switch damage {
        case .replaced: try Data(contentsOf: url).write(to: url, options: .atomic)
        case .shrunk: try other.descriptor.resize(to: 0)
        case .locked: #expect(try other.descriptor.tryLock(.shared))
        case .continued:
            var competing = LocatorTable(at: url)
            _ = competing.intern(edit)
            try competing.save()
        }
        let written = try Data(contentsOf: url)
        #expect(throws: damage.refusal) { try table.save() }
        expectNoDifference(try Data(contentsOf: url), written)
        expectNoDifference(Array(table.locators), [file, view])
        #expect(try other.descriptor.tryLock(.exclusive))
        try other.close()
    }
}

struct ReferenceSlotsTests {
    @Test func givesAHandleOneSlotUntilAnotherProcessAnswersForIt() {
        var slots = ReferenceSlots<String, Int>(limit: 8)
        let bound = [("a", 1, 1), ("b", 1, 1), ("a", 1, 1), ("a", 1, 2), ("a", 1, 2), ("a", 3, 2)].map { handle, owner, receiver in slots.bind(handle, owner: owner, receiver: receiver) }
        expectNoDifference(bound, [0, 1, 0, 2, 2, 3])
        expectNoDifference((0...4).map { slot in slots.reference(in: slot)?.handle }, [nil, "b", nil, "a", nil])
    }

    @Test func retiresTheHandleBoundLongestAgoPastItsLimit() {
        var slots = ReferenceSlots<String, Int>(limit: 2)
        ["a", "b", "a", "c"].forEach { handle in _ = slots.bind(handle, owner: 1, receiver: 1) }
        expectNoDifference((0...2).map { slot in slots.reference(in: slot)?.handle }, ["a", nil, "c"])
        slots.remove(["a"])
        expectNoDifference(Array(slots.live), ["c"])
    }
}
