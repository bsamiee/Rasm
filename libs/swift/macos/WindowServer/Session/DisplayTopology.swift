internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreGraphics
public import Desktop
public import Foundation
internal import Host
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct DisplayTopology: Equatable, Sendable {
    public let displays: [Display]
    public let spacesByDisplay: [UUID: SpaceRecord.ID]
    public let activeDisplayID: Display.ID?
    public internal(set) var managedSpaces: [UUID: [SpaceRecord.ID]] = [:]
    public internal(set) var fullScreenDisplays: Set<UUID> = []

    public static func changes(on connection: ServerConnection) throws(DesktopError) -> some AsyncSequence<Self, Never> & Sendable {
        let (quartz, session) = (try Display.reconfigurations(), try LoginSession.changes())
        let workspace = NSWorkspace.shared
        let screens = NotificationCenter.default.signals(of: NSApplication.self, for: .didChangeScreenParameters)
        let focus = workspace.notificationCenter.signals(of: NSWorkspace.self, for: .didActivateApplication)
        let extents = Mutex<[Display.ID: Double]>([:])
        return changes(on: merge(merge(quartz, screens, focus), merge(session.map { _ in () }, connection.transport.spaceChanges()))) {
            let (screens, focus, layout) = await MainActor.run { (Display.screens(), NSScreen.main?.displayID, connection.spaceLayout) }
            let strips = screens.contains { screen in screen.stageManagerEdge != nil } ? connection.stageManagerWindows : []
            let areas = extents.withLock { known in
                let measured = screens.map { screen in screen.measuring(stageManagerWindows: strips, last: known[screen.id]) }
                known = measured.keyed(by: \.id).compactMapValues(\.stageManagerExtent)
                return measured
            }
            let activeIDs = Set(areas.map(\.id))
            let selected = focus.flatMap { id in activeIDs.contains(id) ? id : nil } ?? CGEvent(source: nil).flatMap { event in areas.first { area in area.bounds.contains(event.location) }?.id }
            let observed = connection.managedDisplays().keyed(by: \.displayUUID) { _, first, _ in first }
            let surfaces = Dictionary(
                areas.compactMap { area -> (UUID, ManagedDisplayRecord)? in
                    let record =
                        switch layout {
                        case .separate: observed[area.uuid]
                        case .shared(let primary): primary.flatMap { observed[$0] } ?? (observed.count == 1 ? observed.values.first : nil)
                        }
                    return record.map { (area.uuid, $0) }
                }, uniquingKeysWith: { first, _ in first })
            return Self(
                displays: areas, spacesByDisplay: surfaces.compactMapValues(\.activation.current), activeDisplayID: selected, managedSpaces: surfaces.mapValues(\.managedSpaceIDs),
                fullScreenDisplays: Set(surfaces.filter { _, record in record.showsFullScreenSpace }.keys))
        }
    }

    static func changes(on triggers: some AsyncSequence<Void, Never> & Sendable, read: @escaping @Sendable () async -> Self) -> some AsyncSequence<Self, Never> & Sendable {
        chain([()].async, triggers).map { _ in await read() }.removeDuplicates()
    }
}
