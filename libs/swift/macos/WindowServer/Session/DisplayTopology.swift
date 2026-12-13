internal import AppKit
internal import AsyncAlgorithms
internal import CoreGraphics
package import Desktop
package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct DisplayTopology: Equatable, Sendable {
    // --- [STATE]

    package let workAreas: [Display.WorkArea]
    package let spacesByDisplay: [UUID: UInt64]
    package let activeDisplayID: UInt32?
    package var managedSpaces: [UUID: [UInt64]] = [:]

    // --- [OBSERVATION]

    package static func changes(on connection: ServerConnection) -> some AsyncSequence<Self, any Error> & Sendable {
        changes(
            {
                let quartz: AsyncStream<Void> =
                    switch Result(catching: { () throws(DesktopError) in try Display.changes() }) {
                    case .success(let stream): stream
                    case .failure: AsyncStream(unfolding: { nil })
                    }
                let workspaceCenter = NSWorkspace.shared.notificationCenter
                let (appKit, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let (screenObserver, focusObserver) = await MainActor.run {
                    (
                        NotificationCenter.default.addObserver(for: NSApplication.DidChangeScreenParametersMessage.self) { _ in continuation.yield() },
                        workspaceCenter.addObserver(of: NSWorkspace.shared, for: NSWorkspace.DidActivateApplicationMessage.self) { _ in continuation.yield() }
                    )
                }
                continuation.onTermination = { _ in
                    NotificationCenter.default.removeObserver(screenObserver)
                    workspaceCenter.removeObserver(focusObserver)
                }
                return merge(quartz, appKit, merge(LoginSession.changes().map { _ in () }, connection.transport.spaceChanges()))
            },
            read: {
                let (areas, focus, layout) = await MainActor.run { (Display.workAreas(), NSScreen.main?.cgDirectDisplayID, connection.spaceLayout) }
                let activeIDs = Set(areas.map(\.id))
                let selected =
                    focus.flatMap { id in activeIDs.contains(id) ? id : nil }
                    ?? CGEvent(source: nil).flatMap { event in areas.first { area in area.bounds.contains(event.location) }?.id }
                let observed = Dictionary(connection.managedDisplays().map { ($0.displayUUID, $0) }, uniquingKeysWith: { first, _ in first })
                let surfaces = Dictionary(
                    areas.compactMap { area -> (UUID, ManagedDisplayRecord)? in
                        let record =
                            switch layout {
                            case .separate: observed[area.uuid]
                            case .shared(let primary): primary.flatMap { observed[$0] } ?? (observed.count == 1 ? observed.values.first : nil)
                            }
                        return record.map { (area.uuid, $0) }
                    },
                    uniquingKeysWith: { first, _ in first }
                )
                return Self(
                    workAreas: areas,
                    spacesByDisplay: surfaces.compactMapValues(\.currentSpaceID),
                    activeDisplayID: selected,
                    managedSpaces: surfaces.mapValues { display in display.spaces.filter(\.isManaged).map(\.id) }
                )
            }
        )
    }

    static func changes<Triggers: AsyncSequence & Sendable>(
        _ triggers: @escaping @Sendable () async -> Triggers,
        read: @escaping @Sendable () async -> Self
    ) -> some AsyncSequence<Self, any Error> & Sendable where Triggers.Element == Void {
        [()].async.flatMap { _ in chain([()].async, await triggers()) }.map { _ in await read() }.removeDuplicates()
    }
}
