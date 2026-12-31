internal import CustomDump
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let written = BarrierTracker.Barriers.Wait(before: .dispatch, visibility: .device)
private let overwritten = BarrierTracker.Barriers.Wait(before: .dispatch, visibility: [])

private final class Memory: NSObject, MTLAllocation, Sendable {
    let allocatedSize = 16

    func used(_ access: ResourceAccess, at bytes: Range<Int>? = nil, in heap: Memory? = nil) -> PassResourceUsage {
        let id = ObjectIdentifier(self)
        let storage = heap.map { heap in StorageIdentity.heap(ObjectIdentifier(heap)) } ?? .allocation(id)
        return PassResourceUsage(resource: self, access: access, storageRegions: [StorageIdentity.Region(storage: storage, origin: id, bytes: bytes)])
    }
}

extension BarrierTracker {
    fileprivate func barriers(for usages: PassResourceUsage...) -> Barriers { barriers(for: Accesses(usages)) }
    fileprivate mutating func record(_ usages: PassResourceUsage...) { record(Accesses(usages)) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct BarrierTests {

    // --- [ACCESSES]

    @Test(
        arguments: [
            ([(.write(stages: .blit), 0..<16)], .read(stages: .dispatch), 0..<16, [written: .blit]), ([(.write(stages: .blit), 0..<16)], .write(stages: .dispatch), 0..<16, [written: .blit]),
            ([(.read(stages: .blit), 0..<16)], .write(stages: .dispatch), 0..<16, [overwritten: .blit]), ([(.read(stages: .blit), 0..<16)], .read(stages: .dispatch), 0..<16, [:]),
            ([(.write(stages: .blit), 0..<8)], .read(stages: .dispatch), 8..<16, [:]),
            ([(.write(stages: .blit), 0..<4), (.write(stages: .fragment), 8..<16)], .read(stages: .dispatch), 0..<4, [written: .blit]),
            ([(.write(stages: .fragment), 8..<16), (.write(stages: .blit), 0..<4)], .read(stages: .dispatch), 4..<8, [:]),
            ([(.write(stages: .blit), 0..<4), (.write(stages: .fragment), 8..<16)], .read(stages: .dispatch), 3..<9, [written: [.blit, .fragment]]),
            ([(.write(stages: .blit), 0..<16), (.write(stages: .fragment), 4..<12)], .read(stages: .dispatch), 0..<4, [written: .blit]),
            ([(.write(stages: .blit), 0..<16), (.write(stages: .fragment), 4..<12)], .read(stages: .dispatch), 12..<16, [written: .blit])
        ] as [([(ResourceAccess, Range<Int>)], ResourceAccess, Range<Int>, [BarrierTracker.Barriers.Wait: MTLStages])]) func aCommandWaitsForTheStagesThatLeftItsBytesAndOnlyWhereOneOfThemWrites(
            earlier: [(ResourceAccess, Range<Int>)], next: ResourceAccess, bytes: Range<Int>, waits: [BarrierTracker.Barriers.Wait: MTLStages]
        )
    {
        let (memory, other) = (Memory(), Memory())
        var tracker = BarrierTracker()
        earlier.forEach { access, bytes in tracker.record(memory.used(access, at: bytes)) }
        let barriers = tracker.barriers(for: memory.used(next, at: bytes))
        expectNoDifference(barriers.waits, waits)
        #expect(barriers.framework.isEmpty)
        #expect(tracker.barriers(for: other.used(next, at: bytes)).isEmpty)
    }

    @Test func twoAllocationsInOneHeapWaitOnlyWhereTheirBytesOverlap() {
        let (heap, first, second) = (Memory(), Memory(), Memory())
        var tracker = BarrierTracker()
        tracker.record(first.used(.write(stages: .blit), at: 0..<8, in: heap))
        let alias = tracker.barriers(for: second.used(.read(stages: .dispatch), at: 7..<16, in: heap))
        expectNoDifference(alias.waits, [.init(before: .dispatch, visibility: [.device, .resourceAlias]): .blit])
        #expect(tracker.barriers(for: second.used(.read(stages: .dispatch), at: 8..<16, in: heap)).isEmpty)
    }

    @Test func oneAccessCoversTheNextOfItsKindAndAWriteStillCounts() {
        let memory = Memory()
        var held = BarrierTracker.Accesses([memory.used(.read(stages: .dispatch))])
        let again = held.include(BarrierTracker.Accesses([memory.used(.read(stages: .dispatch))]))
        let changed = held.include(BarrierTracker.Accesses([memory.used(.readWrite(stages: .dispatch))]))
        #expect(again.regions.isEmpty)
        #expect(changed.regions.values.map(\.writes) == [.dispatch])
    }

    // --- [SUBMISSIONS]

    @Test(arguments: [UInt64(0), 1], [0, 1_000]) func aSubmissionWaitsForAnEarlierOneUntilThatHasEnded(completed: UInt64, unrelated: Int) {
        let memory = Memory()
        let others = (0..<unrelated).map { _ in Memory() }
        defer { extendLifetime(others) }
        var tracker = BarrierTracker()
        tracker.beginSubmission(1, completedThrough: 0)
        tracker.record(BarrierTracker.Accesses(([memory] + others).map { memory in memory.used(.write(stages: .blit)) }))
        tracker.beginSubmission(2, completedThrough: completed)
        expectNoDifference(tracker.barriers(for: memory.used(.read(stages: .dispatch))).waits, completed == 0 ? [written: .blit] : [:])
    }

    @Test(arguments: [UInt64(2), 9]) func aWriteWaitsForTheLaterOfTwoReadersOnceTheFirstHasEnded(second: UInt64) {
        let memory = Memory()
        var tracker = BarrierTracker()
        tracker.beginSubmission(1, completedThrough: 0)
        tracker.record(memory.used(.read(stages: .blit)))
        tracker.beginSubmission(second, completedThrough: 0)
        tracker.record(memory.used(.read(stages: .fragment)))
        tracker.beginSubmission(second + 1, completedThrough: second - 1)
        let waits = tracker.barriers(for: memory.used(.write(stages: .dispatch))).waits
        expectNoDifference(waits, [overwritten: .fragment])
    }

    // --- [FRAMEWORKS]

    @Test func whatAFrameworkWroteIsWaitedForByItsFenceAndNamesNoStage() {
        let (scaled, drawn, unrelated) = (Memory(), Memory(), Memory())
        var tracker = BarrierTracker()
        tracker.beginSubmission(1, completedThrough: 0)
        tracker.recordFramework([scaled.used(.write(stages: .dispatch))])
        tracker.record(drawn.used(.write(stages: .blit)))
        #expect(tracker.barriers(for: unrelated.used(.read(stages: .dispatch))).isEmpty)
        let alone = tracker.barriers(for: scaled.used(.read(stages: .dispatch)))
        #expect(alone.framework == .dispatch)
        expectNoDifference(alone.waits, [:])
        let both = tracker.barriers(for: scaled.used(.read(stages: .dispatch)), drawn.used(.read(stages: .dispatch)))
        #expect(both.framework == .dispatch)
        expectNoDifference(both.waits, [written: .blit])
    }
}
