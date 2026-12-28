internal import CustomDump
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Residency: Equatable {
    var persistent: Set<Int> = []
    var transient: Set<Int> = []

    func applying(_ change: WorkingSet.Change) -> Self {
        func applied(_ held: Set<Int>, _ change: (added: [any MTLAllocation], removed: [any MTLAllocation])) -> Set<Int> {
            held.union(change.added.map(\.allocatedSize)).subtracting(change.removed.map(\.allocatedSize))
        }
        return Self(persistent: applied(persistent, change.persistent), transient: applied(transient, change.transient))
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct WorkingSetTests {
    @Test func refusesAFrameThatNeedsMoreThanTheGPUHoldsAndKeepsNothingOfIt() throws {
        var set = WorkingSet()
        let (owned, small, large) = (Memory(200), Memory(400), Memory(500))
        _ = set.update(adding: [owned], removing: [], owner: nil)
        _ = try set.acquire([small], limit: 1_000)
        #expect(throws: RenderingError.unmet(.workingSet(bytes: 1_100, limit: 1_000))) { try set.acquire([small, large], limit: 1_000) }
        #expect(set.size == 600)
        set.retire([small])
        expectNoDifference(Residency(transient: [400]).applying(set.flush()), Residency())
    }

    @Test func givesTheMemoryOfAnEndedFrameToTheNext() throws {
        var set = WorkingSet()
        let (first, second) = (Memory(700), Memory(800))
        _ = try set.acquire([first], limit: 1_000)
        set.retire([first])
        let change = try set.acquire([second, second], limit: 1_000)
        expectNoDifference(Residency(transient: [700]).applying(change), Residency(transient: [800]))
        #expect(set.size == 800)
    }

    @Test func memoryStaysUntilItsLastOwnerAndFrameAreGone() throws {
        var set = WorkingSet()
        let (texture, buffer) = (Memory(10), Memory(20))
        let (first, second) = (ObjectIdentifier(Memory.self), ObjectIdentifier(WorkingSet.self))
        let sent = try [set.acquire([texture, buffer], limit: 100), set.acquire([texture], limit: 100)]
        let owned = [set.update(adding: [texture], removing: [], owner: first), set.update(adding: [texture], removing: [], owner: second)]
        set.retire([texture, buffer])
        let ended = [set.flush()]
        let released = [set.update(adding: [], removing: [texture], owner: first), set.update(adding: [], removing: [texture], owner: second)]
        set.retire([texture])
        let changes = sent + owned + ended + released + [set.flush()]
        expectNoDifference(
            changes.indices.map { index in changes[...index].reduce(Residency()) { held, change in held.applying(change) } },
            [
                Residency(transient: [10, 20]), Residency(transient: [10, 20]), Residency(persistent: [10], transient: [20]), Residency(persistent: [10], transient: [20]), Residency(persistent: [10]),
                Residency(persistent: [10]), Residency(transient: [10]), Residency()
            ])
        #expect(set.size == 0)
    }
}
