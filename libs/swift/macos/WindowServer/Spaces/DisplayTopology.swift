internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreGraphics
public import Desktop
public import Foundation
internal import Host
public import Processes
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum Dock: Sendable {
    static let bundleIdentifier = "com.apple.dock"

    public static var process: ProcessInstance? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).lazy.filter { !$0.isTerminated }.firstNonNil { try? ProcessInstance(of: $0.processIdentifier) }
    }

    public static func changes() -> some AsyncSequence<ProcessInstance?, Never> & Sendable {
        let notifications = NSWorkspace.shared.notificationCenter
        return merge(notifications.signals(of: NSWorkspace.self, for: .didLaunchApplication), notifications.signals(of: NSWorkspace.self, for: .didTerminateApplication)).map { process }
            .removeDuplicates()
    }
}

public struct DisplayTopology: Equatable, Sendable {
    public let displays: [Display]
    public let spacesByDisplay: [UUID: SpaceRecord.ID]
    public let activeDisplayID: Display.ID?
    public internal(set) var managedSpaces: [UUID: [SpaceRecord.ID]] = [:]
    public internal(set) var fullScreenDisplays: Set<UUID> = []
    public internal(set) var dock: ProcessInstance? = nil

    public static func current(on connection: ServerConnection) async -> Self { await current(on: connection, extents: Mutex([:])) }

    public static func changes(on connection: ServerConnection) throws(DesktopError) -> some AsyncSequence<Self, Never> & Sendable {
        let (quartz, session) = (try Display.reconfigurations(), try LoginSession.changes())
        let workspace = NSWorkspace.shared
        let screens = NotificationCenter.default.signals(of: NSApplication.self, for: .didChangeScreenParameters)
        let focus = workspace.notificationCenter.signals(of: NSWorkspace.self, for: .didActivateApplication)
        let extents = Mutex<[Display.ID: Double]>([:])
        let activity = merge(session.map { _ in () }, connection.transport.spaceChanges(), Dock.changes().map { _ in () })
        return changes(on: merge(merge(quartz, screens, focus), activity)) { await current(on: connection, extents: extents) }
    }

    private static func current(on connection: ServerConnection, extents: borrowing Mutex<[Display.ID: Double]>) async -> Self {
        let (screens, focus, layout) = await MainActor.run { (Display.screens(), NSScreen.main?.displayID, connection.spaceLayout) }
        let strips = screens.first { $0.stageManagerEdge != nil }.map { _ in connection.stageManagerWindows } ?? []
        let areas = extents.withLock { known in
            let measured = screens.map { screen in screen.measuring(stageManagerWindows: strips, last: known[screen.id]) }
            known = measured.keyed(by: \.id).compactMapValues(\.stageManagerExtent)
            return measured
        }
        let selected = focus.flatMap { id in areas.first { $0.id == id }?.id } ?? CGEvent(source: nil).flatMap { event in areas.first { area in area.bounds.contains(event.location) }?.id }
        let observed = connection.managedDisplays().keyed(by: \.displayUUID) { _, first, _ in first }
        let visible = areas.keyed(by: \.uuid)
        let surfaces: [UUID: ManagedDisplayRecord] =
            switch layout {
            case .separate: observed.filter { uuid, _ in visible[uuid] != nil }
            case .shared(let primary):
                switch (primary.flatMap { observed[$0] }, observed.count) {
                case (let display?, _): visible.mapValues { _ in display }
                case (nil, 1): observed.values.first.map { display in visible.mapValues { _ in display } } ?? [:]
                default: [:]
                }
            }
        return Self(
            displays: areas, spacesByDisplay: surfaces.compactMapValues(\.activation.current), activeDisplayID: selected, managedSpaces: surfaces.mapValues(\.managedSpaceIDs),
            fullScreenDisplays: Set(surfaces.filter { _, record in record.showsFullScreenSpace }.keys), dock: Dock.process)
    }

    static func changes(on triggers: some AsyncSequence<Void, Never> & Sendable, read: @escaping @Sendable () async -> Self) -> some AsyncSequence<Self, Never> & Sendable {
        chain([()].async, triggers).map { _ in await read() }.removeDuplicates()
    }
}
