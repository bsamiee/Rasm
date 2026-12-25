internal import AppKit
internal import CustomDump
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct LocatorTableTests {
    private let url: URL
    private let locators = ["file", "edit", "view"].map { label in Locator(steps: [Locator.Step(role: .element(.button), key: .label(value: label))]) }

    init() throws { url = try TemporaryFolder.current.url.appending(components: "tables", "42@1700000000") }

    private func refs() -> [Int] {
        var table = LocatorTable(at: url)
        return locators.map { locator in table.intern(locator) }
    }

    @Test func keepsEachReferenceForTheNextReaderOnceSaved() throws {
        var table = LocatorTable(at: url)
        _ = table.intern(locators[2])
        #expect(try Data(contentsOf: url).isEmpty)
        try table.save()
        _ = table.intern(locators[1])
        try table.save()
        try table.save()
        expectNoDifference(refs(), [2, 1, 0])
        expectNoDifference(try Data(contentsOf: url).count { byte in byte == UInt8(ascii: "\n") }, 2)
    }

    @Test(arguments: ["[{\"key\":", "[{\"key\":\n[]\n"]) func readsTheLinesBeforeADamagedOneAndWritesOnFromThere(damage: String) throws {
        var table = LocatorTable(at: url)
        _ = table.intern(locators[2])
        try table.save()
        try (Data(contentsOf: url) + Data(damage.utf8)).write(to: url)
        var repaired = LocatorTable(at: url)
        expectNoDifference(repaired.intern(locators[1]), 1)
        try repaired.save()
        expectNoDifference(refs(), [2, 1, 0])
    }

    @Test func refusesToSaveWhereNoFileCanStandAndKeepsItsReferences() throws {
        try Data().write(to: url.deletingLastPathComponent())
        var table = LocatorTable(at: url)
        expectNoDifference(table.intern(locators[0]), 0)
        #expect(throws: AutomationError.self) { try table.save() }
        expectNoDifference(table.intern(locators[0]), 0)
    }
}

struct ReferenceSlotsTests {
    @Test func givesAHandleOneSlotUntilAnotherProcessAnswersForIt() {
        var slots = ReferenceSlots<String, Int>(limit: 8)
        let bound = [("a", 1), ("b", 1), ("a", 1), ("a", 2), ("a", 2)].map { handle, receiver in slots.bind(handle, owner: 1, receiver: receiver) }
        expectNoDifference(bound, [0, 1, 0, 2, 2])
        expectNoDifference((0...3).map { slot in slots.reference(in: slot)?.handle }, [nil, "b", "a", nil])
    }

    @Test func retiresTheHandleBoundLongestAgoPastItsLimit() {
        var slots = ReferenceSlots<String, Int>(limit: 2)
        ["a", "b", "a", "c"].forEach { handle in _ = slots.bind(handle, owner: 1, receiver: 1) }
        expectNoDifference((0...2).map { slot in slots.reference(in: slot)?.handle }, ["a", nil, "c"])
        slots.remove("a")
        expectNoDifference(Array(slots.live), ["c"])
    }
}
