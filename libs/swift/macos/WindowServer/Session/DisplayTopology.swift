internal import AsyncAlgorithms
package import Desktop
package import Foundation
internal import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

package struct DisplayTopology: Equatable, Sendable {
    // --- [STATE]

    package let workAreas: [Display.WorkArea]
    package let spacesByDisplay: [UUID: UInt64]
    package let activeDisplayID: UInt32?

    // --- [OBSERVATION]

    package static func changes(on connection: ServerConnection) -> some AsyncSequence<Self, any Error> & Sendable {
        changes {
            merge(try Display.changes(), LoginSession.changes().map { _ in () }, try connection.notifications(for: [.activeSpaceChanged]).map { _ in () })
        } read: {
            let workAreas = await MainActor.run { Display.workAreas() }
            let active = try Display.list()
            return Self(workAreas: workAreas, spacesByDisplay: connection.currentSpacesByDisplay(), activeDisplayID: (active.first(where: \.isMain) ?? active.first)?.id ?? workAreas.first?.id)
        }
    }

    static func changes<Triggers: AsyncSequence & Sendable>(
        _ triggers: @escaping @Sendable () throws -> Triggers, read: @escaping @Sendable () async throws -> Self
    ) -> some AsyncSequence<Self, any Error> & Sendable where Triggers.Element == Void {
        [()].async.flatMap { _ in chain([()].async, try triggers()) }.map { _ in try await read() }.removeDuplicates()
    }
}
