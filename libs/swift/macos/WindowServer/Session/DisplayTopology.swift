internal import AppKit
internal import AsyncAlgorithms
public import CoreGraphics
public import Desktop
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct DisplayTopology: Equatable, Sendable {
    public let workAreas: [Display.WorkArea]
    public let spacesByDisplay: [UUID: UInt64]
    public let activeDisplayID: CGDirectDisplayID?
    public internal(set) var managedSpaces: [UUID: [UInt64]] = [:]

    public static func changes(on connection: ServerConnection) async throws(DesktopError) -> some AsyncSequence<Self, Never> & Sendable {
        let (quartz, session) = (try Display.changes(), try LoginSession.changes())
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
        return changes(on: merge(quartz, appKit, merge(session.map { _ in () }, connection.transport.spaceChanges()))) {
            let (areas, focus, layout) = await MainActor.run { (Display.workAreas(), NSScreen.main?.cgDirectDisplayID, connection.spaceLayout) }
            let activeIDs = Set(areas.map(\.id))
            let selected = focus.flatMap { id in activeIDs.contains(id) ? id : nil } ?? CGEvent(source: nil).flatMap { event in areas.first { area in area.bounds.contains(event.location) }?.id }
            let observed = Dictionary(connection.managedDisplays().map { ($0.displayUUID, $0) }, uniquingKeysWith: { first, _ in first })
            let surfaces = Dictionary(
                areas.compactMap { area -> (UUID, ManagedDisplayRecord)? in
                    let record =
                        switch layout {
                        case .separate: observed[area.uuid]
                        case .shared(let primary): primary.flatMap { observed[$0] } ?? (observed.count == 1 ? observed.values.first : nil)
                        }
                    return record.map { (area.uuid, $0) }
                }, uniquingKeysWith: { first, _ in first })
            return Self(workAreas: areas, spacesByDisplay: surfaces.compactMapValues(\.currentSpaceID), activeDisplayID: selected, managedSpaces: surfaces.mapValues(\.managedSpaceIDs))
        }
    }

    static func changes(on triggers: some AsyncSequence<Void, Never> & Sendable, read: @escaping @Sendable () async -> Self) -> some AsyncSequence<Self, Never> & Sendable {
        chain([()].async, triggers).map { _ in await read() }.removeDuplicates()
    }
}
