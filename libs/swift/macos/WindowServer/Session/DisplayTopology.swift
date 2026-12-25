internal import AppKit
internal import AsyncAlgorithms
public import CoreGraphics
public import Desktop
public import Foundation
internal import Host

// --- [TYPES] ---------------------------------------------------------------------------

public struct DisplayTopology: Equatable, Sendable {
    public let displays: [Display]
    public let spacesByDisplay: [UUID: UInt64]
    public let activeDisplayID: Display.ID?
    public internal(set) var managedSpaces: [UUID: [UInt64]] = [:]

    public static func changes(on connection: ServerConnection) throws(DesktopError) -> some AsyncSequence<Self, Never> & Sendable {
        let (quartz, session) = (try Display.reconfigurations(), try LoginSession.changes())
        let workspace = NSWorkspace.shared
        let screens = NotificationCenter.default.stream { center, changed in [center.addObserver(for: NSApplication.DidChangeScreenParametersMessage.self) { _ in changed.yield() }] }
        let focus = workspace.notificationCenter.stream { center, changed in [center.addObserver(of: workspace, for: NSWorkspace.DidActivateApplicationMessage.self) { _ in changed.yield() }] }
        return changes(on: merge(merge(quartz, screens, focus), merge(session.map { _ in () }, connection.transport.spaceChanges()))) {
            let (areas, focus, layout) = await MainActor.run { (Display.screens(), (NSScreen.main?.cgDirectDisplayID).map(Display.ID.init(rawValue:)), connection.spaceLayout) }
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
            return Self(displays: areas, spacesByDisplay: surfaces.compactMapValues(\.currentSpaceID), activeDisplayID: selected, managedSpaces: surfaces.mapValues(\.managedSpaceIDs))
        }
    }

    static func changes(on triggers: some AsyncSequence<Void, Never> & Sendable, read: @escaping @Sendable () async -> Self) -> some AsyncSequence<Self, Never> & Sendable {
        chain([()].async, triggers).map { _ in await read() }.removeDuplicates()
    }
}
