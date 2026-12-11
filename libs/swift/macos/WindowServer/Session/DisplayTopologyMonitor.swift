internal import AsyncAlgorithms
package import Desktop
package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct TopologySnapshot: Equatable, Sendable {
    package let workAreas: [Display.WorkArea]
    package let spacesByDisplay: [UUID: UInt64]
    package let activeDisplayID: UInt32?

    package init(
        workAreas: [Display.WorkArea],
        spacesByDisplay: [UUID: UInt64],
        activeDisplayID: UInt32?,
    ) {
        self.workAreas = workAreas
        self.spacesByDisplay = spacesByDisplay
        self.activeDisplayID = activeDisplayID
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct DisplayTopologyMonitor<SpaceChanges: AsyncSequence & Sendable>: Sendable where SpaceChanges.Element == WindowServerEvent {
    // --- [STREAMS]

    private let makeDisplayStream: @Sendable () throws -> AsyncStream<Void>
    private let makeSessionStream: @Sendable () -> AsyncStream<Void>
    private let makeSpaceStream: @Sendable () throws -> SpaceChanges
    private let readSnapshot: @Sendable () async throws -> TopologySnapshot

    // --- [INITIALIZATION]

    package init(catalog: WindowCatalog, connection: ServerConnection) where SpaceChanges == AsyncThrowingStream<WindowServerEvent, any Error> {
        self.init(
            displayChanges: { try Display.changes() },
            sessionChanges: {
                let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let task = Task {
                    for await _ in LoginSession.changes() {
                        continuation.yield(())
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
                return stream
            },
            spaceChanges: { try connection.notifications(for: [.activeSpaceChanged]) },
            readSnapshot: {
                let workAreas = await MainActor.run { Display.workAreas() }
                let activeDisplays = try Display.active()
                return TopologySnapshot(
                    workAreas: workAreas,
                    spacesByDisplay: catalog.currentSpacesByDisplay(),
                    activeDisplayID: activeDisplays.first(where: \.isMain)?.id ?? activeDisplays.first?.id ?? workAreas.first?.id,
                )
            },
        )
    }

    package init(
        displayChanges: @escaping @Sendable () throws -> AsyncStream<Void>,
        sessionChanges: @escaping @Sendable () -> AsyncStream<Void>,
        spaceChanges: @escaping @Sendable () throws -> SpaceChanges,
        readSnapshot: @escaping @Sendable () async throws -> TopologySnapshot,
    ) {
        makeDisplayStream = displayChanges
        makeSessionStream = sessionChanges
        makeSpaceStream = spaceChanges
        self.readSnapshot = readSnapshot
    }

    // --- [OBSERVATION]

    package func snapshots() -> AsyncThrowingStream<TopologySnapshot, any Error> {
        let (stream, continuation) = AsyncThrowingStream<TopologySnapshot, any Error>.makeStream()
        let task = Task {
            do {
                let snapshots = chain(
                    [()].async,
                    merge(
                        try makeDisplayStream(),
                        makeSessionStream(),
                        try makeSpaceStream().map { _ in () },
                    ),
                )
                .map { _ in try await readSnapshot() }
                .removeDuplicates()
                for try await snapshot in snapshots {
                    if case .terminated = continuation.yield(snapshot) { break }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
