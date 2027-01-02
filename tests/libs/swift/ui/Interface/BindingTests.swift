internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Synchronization
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

extension Binding where Value: Sendable {
    init(storing value: Value) {
        let state = Mutex(value)
        self.init(get: { state.withLock(\.self) }, set: { next in state.withLock { $0 = next } })
    }
}

private struct Branch: Equatable, Identifiable, Sendable {
    let id: Int
    var name: String
    var children: [Self]?
}

// --- [TESTS] ---------------------------------------------------------------------------

struct BindingTests {
    @MainActor @Test func enablingAnOptionalRetainsItsCurrentValue() {
        let count = Binding<Int?>(storing: nil)
        let present = count.isPresent(or: 5)
        #expect(!present.wrappedValue)
        present.wrappedValue = true
        #expect(count.wrappedValue == 5)
        count.wrappedValue = 9
        present.wrappedValue = true
        #expect(count.wrappedValue == 9)
        present.wrappedValue = false
        #expect(count.wrappedValue == nil)
    }

    @MainActor @Test func durationEditsUseTheSuppliedUnitAndIgnoreUnrepresentableInput() {
        let time = Binding<Duration>(storing: .milliseconds(750))
        let intervals = time.units(of: .milliseconds(500))
        #expect(intervals.wrappedValue == 1.5)
        intervals.wrappedValue = -0.25
        #expect(time.wrappedValue == .milliseconds(-125))
        intervals.wrappedValue = .infinity
        #expect(time.wrappedValue == .milliseconds(-125))
        let scale = NumericScale.durations(.seconds(-1) ... .seconds(2), in: .milliseconds(500), step: .milliseconds(250))
        #expect(scale.range == (-2...4))
        #expect(scale.step == 0.5)
        #expect(NumericScale.durations(in: .zero).isEmpty)
    }

    @MainActor @Test func closingOneCaseLeavesTheOneThatFollowedIt() {
        let destination = Binding<Overlay.Phase?>(storing: .confirmingClose(.escape))
        let (closing, queued): (Binding<DismissReason?>, Binding<Bool>) = (destination[case: \.confirmingClose], destination[case: \.queued])
        closing.wrappedValue = .backdrop
        let edited = destination.wrappedValue
        destination.wrappedValue = .queued
        closing.wrappedValue = nil
        let followed = destination.wrappedValue
        queued.wrappedValue = false
        expectNoDifference([edited, followed, destination.wrappedValue], [.confirmingClose(.backdrop), .queued, nil])
    }

    @MainActor @Test func controlOfACaseKeepsItsLastValueOnceTheCaseIsGone() throws {
        let phase = Binding(storing: Overlay.Phase.confirmingClose(.escape))
        let reason: Binding<DismissReason> = try #require(phase[case: \.confirmingClose])
        phase.wrappedValue = .presented
        reason.wrappedValue = .backdrop
        expectNoDifference(reason.wrappedValue, .escape)
        expectNoDifference(phase.wrappedValue, .presented)
    }

    @MainActor @Test func aRowIsEditedByIdentityWhereverItStands() throws {
        let rows = Binding(storing: [Branch(id: 1, name: "one"), Branch(id: 2, name: "two")])
        let second: Binding<Branch> = try #require(rows.element(id: 2))
        rows.wrappedValue.reverse()
        second.wrappedValue.name = "zwei"
        expectNoDifference(rows.wrappedValue.map(\.name), ["zwei", "one"])
        rows.wrappedValue.removeFirst()
        second.wrappedValue.name = "gone"
        expectNoDifference(rows.wrappedValue.map(\.name), ["one"])
        #expect(rows.element(id: 7) as Binding<Branch>? == nil)
    }

    @MainActor @Test func aNestedRowIsEditedInPlace() throws {
        let tree = Binding(storing: [Branch(id: 1, name: "root", children: [Branch(id: 2, name: "leaf"), Branch(id: 3, name: "other")])])
        let leaf = try #require(tree.element(id: 2, children: \.children))
        leaf.wrappedValue.name = "edited"
        expectNoDifference(tree.wrappedValue, [Branch(id: 1, name: "root", children: [Branch(id: 2, name: "edited"), Branch(id: 3, name: "other")])])
        #expect(tree.element(id: 9, children: \.children) == nil)
    }

    @MainActor @Test func aBindingCannotChangeIdentityOrOverwriteAnotherRowWithTheSameID() throws {
        let rows = Binding(storing: [Branch(id: 1, name: "first"), Branch(id: 1, name: "second")])
        let first = try #require(rows.element(id: 1))
        first.wrappedValue.name = "changed"
        first.wrappedValue = Branch(id: 2, name: "other")
        expectNoDifference(rows.wrappedValue, [Branch(id: 1, name: "changed"), Branch(id: 1, name: "second")])
    }

    @Test func storedValuesUseTheSuppliedCodingStrategies() {
        let source = Binding<Data?>(storing: Data("42".utf8))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let date = source.decoded(or: Date.distantPast, decoder: decoder, encoder: encoder)
        #expect(date.wrappedValue == Date(timeIntervalSince1970: 42))
        date.wrappedValue = Date(timeIntervalSince1970: 84)
        #expect(source.wrappedValue == Data("84".utf8))
    }

    @Test func aMissingValueReadsItsStandInAndAnEmptyOneIsLeftOut() {
        var note: String?
        expectNoDifference(note[default: "Untitled"], "Untitled")
        note[default: "Untitled"] = "Plan"
        expectNoDifference(note, "Plan")
        note[omitting: ""] = ""
        expectNoDifference(note, nil)
    }

    @Test func anEndOfARangePushesTheOtherAlong() {
        var range = 2...5
        range.start = 9
        expectNoDifference(range, 9...9)
        range.end = 4
        expectNoDifference(range, 4...4)
    }

    @Test(arguments: [(-3, 0), (4, 4), (12, 10)]) func aLimitedValueStaysWithinItsLimits(written: Int, stored: Int) {
        var value = 5
        value[within: 0...10] = written
        expectNoDifference(value, stored)
        expectNoDifference(written[within: 0...10], stored)
    }
}
