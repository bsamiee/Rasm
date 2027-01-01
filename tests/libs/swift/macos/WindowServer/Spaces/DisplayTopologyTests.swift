internal import AsyncAlgorithms
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Synchronization
internal import Tagged
internal import Testing

@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct DisplayTopologyTests {
    private let display = Display(configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), uuid: UUID()), usableBounds: CGRect(x: 0, y: 24, width: 1440, height: 876))

    private func delivered(of readings: [SpaceRecord.ID?], activations: Set<Int> = [], isCurrent: @escaping @Sendable (Display.Configuration) -> Bool = { _ in true }) async -> [SpaceRecord.ID?] {
        let pending = Mutex(readings[...])
        let (ordinary, native) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        let changes = DisplayTopology.changes(on: ordinary.stream, including: native.stream, isCurrent: isCurrent) { [display] in
            let (space, next) = pending.withLock { held in (held.popFirst() ?? nil, held.indices.first) }
            switch next {
            case let index?: (activations.contains(index) ? native : ordinary).continuation.yield()
            case nil: [ordinary, native].forEach { stream in stream.continuation.finish() }
            }
            return space.map { id in DisplayTopology(displays: [display], spacesByDisplay: [display.uuid: id], activeDisplayID: display.id) }
        }
        return await Array(changes.map { [display] in $0.spacesByDisplay[display.uuid] })
    }

    @Test(arguments: [([], [1, 2]), ([1, 2], [1, 1, 2])] as [(Set<Int>, [SpaceRecord.ID?])]) func anEqualTopologyIsToldAgainOnlyAfterAnActivation(
        activations: Set<Int>, expected: [SpaceRecord.ID?]
    ) async {
        let seen = await delivered(of: [1, 1, 2], activations: activations)
        expectNoDifference(seen, expected)
    }

    @Test func anActivationWhoseReadingFailedIsToldOnceWithTheNextOne() async {
        let seen = await delivered(of: [1, nil, 1, 1], activations: [1])
        expectNoDifference(seen, [1, 1])
    }

    @Test func aReadingThatFailsOrNamesADetachedDisplayIsLeftOut() async {
        let read = await delivered(of: [nil, 1, nil, 2])
        expectNoDifference(read, [1, 2])
        let detached = await delivered(of: [1, 2], isCurrent: { _ in false })
        expectNoDifference(detached, [])
    }
}
