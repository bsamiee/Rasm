internal import CustomDump
internal import Foundation
internal import Metal
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Memory: NSObject, MTLAllocation, Sendable {
    let allocatedSize: Int
    init(_ size: Int) { allocatedSize = size }
}

extension [any MTLAllocation] { fileprivate func holds(_ expected: Memory...) -> Bool { count == expected.count && zip(self, expected).allSatisfy { first, second in first === second } } }

extension WorkingSet.Change { fileprivate var balance: SIMD2<Int> { SIMD2(persistent.added.count - persistent.removed.count, transient.added.count - transient.removed.count) } }

// --- [TESTS] ---------------------------------------------------------------------------

struct WorkingSetTests {
    @Test func refusesAFrameThatNeedsMoreThanTheGPUHoldsAndKeepsNothingOfIt() throws {
        var set = WorkingSet()
        let (small, large) = (Memory(600), Memory(500))
        _ = try set.acquire([small], limit: 1_000)
        #expect(throws: RenderingError.unmet(.workingSet(bytes: 1_100, limit: 1_000))) { try set.acquire([small, large], limit: 1_000) }
        #expect(set.size == 600)
        set.retire([small])
        #expect(set.flush().transient.removed.holds(small))
    }

    @Test func givesTheMemoryOfAnEndedFrameToTheNext() throws {
        var set = WorkingSet()
        let (first, second) = (Memory(700), Memory(800))
        _ = try set.acquire([first], limit: 1_000)
        set.retire([first])
        let change = try set.acquire([second, second], limit: 1_000)
        #expect(change.transient.added.holds(second) && change.transient.removed.holds(first))
        #expect(set.size == 800)
    }

    @Test func keepsMemoryUntilTheLastFrameUsingItEnds() throws {
        var set = WorkingSet()
        let shared = Memory(700)
        #expect(try set.acquire([shared], limit: 1_000).transient.added.holds(shared))
        #expect(try set.acquire([shared], limit: 1_000).transient.added.isEmpty)
        set.retire([shared])
        #expect(set.flush().transient.removed.isEmpty)
        set.retire([shared])
        #expect(set.flush().transient.removed.holds(shared))
        #expect(set.size == 0)
    }

    @Test func memoryIsHeldOnceUntilItsLastOwnerAndFrameAreGone() throws {
        var set = WorkingSet()
        let texture = Memory(10)
        let (first, second) = (ObjectIdentifier(Memory.self), ObjectIdentifier(WorkingSet.self))
        let held = try [
            set.acquire([texture], limit: 100), set.update(adding: [texture], removing: [], owner: first), set.update(adding: [texture], removing: [], owner: second),
            set.update(adding: [], removing: [texture], owner: first), set.update(adding: [], removing: [texture], owner: second)
        ]
        set.retire([texture])
        let balances = (held + [set.flush()]).map(\.balance)
        let totals = balances.indices.map { index in balances[...index].reduce(.zero, &+) }
        expectNoDifference(totals, [SIMD2(0, 1), SIMD2(1, 0), SIMD2(1, 0), SIMD2(1, 0), SIMD2(0, 1), SIMD2(0, 0)])
        #expect(set.size == 0)
    }

    @Test func countsMemoryOfOwnersAgainstTheLimit() throws {
        var set = WorkingSet()
        _ = set.update(adding: [Memory(900)], removing: [], owner: nil)
        #expect(throws: RenderingError.unmet(.workingSet(bytes: 1_100, limit: 1_000))) { try set.acquire([Memory(200)], limit: 1_000) }
    }

    @Test(arguments: [
        (MTLSize(width: 4_294_967_295, height: 1, depth: 1), 1, true), (MTLSize(width: 4_294_967_296, height: 1, depth: 1), 1, false), (MTLSize(width: 1, height: 4_294_967_296, depth: 1), 1, false),
        (MTLSize(width: 1, height: 1, depth: 4_294_967_296), 1, false), (MTLSize(width: 134_217_728, height: 1, depth: 1), 32, false), (MTLSize(width: 0, height: 1, depth: 1), 1, false),
        (MTLSize(width: -1, height: 1, depth: 1), 1, false)
    ]) func refusesAGridMetalWouldCutShort(_ extent: MTLSize, _ group: Int, _ accepted: Bool) { #expect(Renderer.isCountable(extent, by: MTLSize(width: group, height: 1, depth: 1)) == accepted) }
}
