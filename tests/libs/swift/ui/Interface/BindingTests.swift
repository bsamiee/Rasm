internal import CasePathsCore
internal import CustomDump
internal import SwiftUI
internal import Synchronization
internal import Testing

@testable import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Test func closingOneCaseLeavesTheOneThatFollowedIt() {
    let state = Mutex<Overlay.Phase?>(.confirmingClose(.escape))
    let destination = Binding<Overlay.Phase?>(get: { state.withLock(\.self) }, set: { next in state.withLock { $0 = next } })
    let (closing, queued): (Binding<DismissReason?>, Binding<Bool>) = (destination[case: \.confirmingClose], destination[case: \.queued])
    closing.wrappedValue = .backdrop
    let edited = state.withLock(\.self)
    destination.wrappedValue = .queued
    closing.wrappedValue = nil
    let followed = state.withLock(\.self)
    queued.wrappedValue = false
    expectNoDifference([edited, followed, state.withLock(\.self)], [.confirmingClose(.backdrop), .queued, nil])
}

@MainActor @Test func controlOfACaseKeepsItsLastValueOnceTheCaseIsGone() throws {
    let state = Mutex(Overlay.Phase.confirmingClose(.escape))
    let phase = Binding(get: { state.withLock(\.self) }, set: { next in state.withLock { $0 = next } })
    let reason: Binding<DismissReason> = try #require(phase[case: \.confirmingClose])
    phase.wrappedValue = .presented
    reason.wrappedValue = .backdrop
    expectNoDifference(reason.wrappedValue, .escape)
    expectNoDifference(phase.wrappedValue, .presented)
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
