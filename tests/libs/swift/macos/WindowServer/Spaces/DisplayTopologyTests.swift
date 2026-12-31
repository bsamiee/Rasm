internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct DisplayTopologyTests {
    private let uuid = UUID()

    private func topology(space: SpaceRecord.ID) -> DisplayTopology {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let display = Display(configuration: .init(id: 1, bounds: bounds, uuid: uuid), usableBounds: CGRect(x: 0, y: 24, width: 1440, height: 876))
        return DisplayTopology(displays: [display], spacesByDisplay: [uuid: space], activeDisplayID: 1)
    }

    private func delivered(of readings: [SpaceRecord.ID?], native: Bool = false, isCurrent: @escaping @Sendable (Display.Configuration) -> Bool = { _ in true }) async -> [SpaceRecord.ID?] {
        let topologies = Mutex(readings.map { space in space.map(topology(space:)) }[...])
        let (ordinary, activations) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        readings.dropFirst().forEach { _ in (native ? activations : ordinary).continuation.yield() }
        [ordinary, activations].forEach { stream in stream.continuation.finish() }
        let changes = DisplayTopology.changes(on: ordinary.stream, including: activations.stream, isCurrent: isCurrent) { topologies.withLock { held in held.popFirst() ?? nil } }
        return await changes.reduce(into: []) { seen, topology in seen.append(topology.spacesByDisplay[uuid]) }
    }

    @Test(arguments: [(false, [1, 2]), (true, [1, 1, 2])] as [(Bool, [SpaceRecord.ID?])]) func anEqualTopologyIsToldAgainOnlyAfterAnActivation(native: Bool, expected: [SpaceRecord.ID?]) async {
        let seen = await delivered(of: [1, 1, 2], native: native)
        expectNoDifference(seen, expected)
    }

    @Test func anActivationWhoseReadingFailedIsToldOnceWithTheNextOne() async {
        let (triggers, activations) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        let topologies = Mutex(([1, nil, 1, 1] as [SpaceRecord.ID?]).map { space in space.map(topology(space:)) }[...])
        let (reads, read) = AsyncStream<Void>.makeStream()
        let changes = DisplayTopology.changes(on: triggers.stream, including: activations.stream) {
            read.yield()
            return topologies.withLock { held in held.popFirst() ?? nil }
        }
        async let delivered = changes.reduce(into: 0) { count, _ in count += 1 }
        var progress = reads.makeAsyncIterator()
        _ = await progress.next()
        activations.continuation.yield()
        _ = await progress.next()
        triggers.continuation.yield()
        _ = await progress.next()
        triggers.continuation.yield()
        [triggers, activations].forEach { stream in stream.continuation.finish() }
        let count = await delivered
        expectNoDifference(count, 2)
    }

    @Test func aReadingThatFailsOrNamesADetachedDisplayIsLeftOut() async {
        let read = await delivered(of: [nil, 1, nil, 2])
        expectNoDifference(read, [1, 2])
        let detached = await delivered(of: [1, 2], isCurrent: { _ in false })
        expectNoDifference(detached, [])
    }
}
