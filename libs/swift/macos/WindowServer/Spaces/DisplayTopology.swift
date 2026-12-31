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

public struct DisplayTopology: Equatable, Sendable {
    private struct Reading: Sendable {
        let topology: DisplayTopology?
        let isNative: Bool
    }

    public let displays: [Display]
    public let spacesByDisplay: [UUID: SpaceRecord.ID]
    public let activeDisplayID: Display.ID?
    public internal(set) var managedSpaces: [UUID: [SpaceRecord.ID]] = [:]
    public internal(set) var fullScreenDisplays: Set<UUID> = []
    public internal(set) var dock: ProcessInstance? = nil
    package internal(set) var observation: Display.Observation? = nil

    private init(_ screens: [Display], focus: Display.ID?, layout: SpaceLayout, reusing accepted: [Display] = [], on connection: ServerConnection) {
        let strips = screens.contains { $0.stageManagerEdge != nil } ? connection.stageManagerWindows : []
        displays = screens.map { screen in
            let prior = accepted.first { display in display.configuration == screen.configuration && display.stageManagerEdge == screen.stageManagerEdge && display.configuration.isCurrentAttachment }
            return screen.measuring(stageManagerWindows: strips, last: prior?.stageManagerExtent)
        }
        let focused = displays.first { display in display.id == focus && display.isUsable }?.id
        let location = focused == nil ? CGEvent(source: nil)?.location : nil
        activeDisplayID = focused ?? location.flatMap { [displays] point in displays.display(at: point)?.id }
        let records = connection.managedDisplays()
        let grouped = Dictionary(grouping: records, by: \.displayUUID)
        let registered = Set(displays.compactMap(\.configuration.registeredUUID))
        let surfaces: [UUID: ManagedDisplayRecord] =
            switch layout {
            case .separate: grouped.filter { uuid, matches in matches.count == 1 && registered.contains(uuid) }.compactMapValues(\.first)
            case .shared(let primary): Self.sharedSpaces(primary.flatMap { grouped[$0] } ?? records, on: displays)
            }
        spacesByDisplay = surfaces.compactMapValues(\.activation.current)
        managedSpaces = surfaces.mapValues(\.managedSpaceIDs)
        fullScreenDisplays = Set(surfaces.filter { _, record in record.showsFullScreenSpace }.keys)
        dock = Dock.process
    }

    private static func sharedSpaces(_ records: [ManagedDisplayRecord], on displays: [Display]) -> [UUID: ManagedDisplayRecord] {
        records.count == 1 ? Set(displays.map(\.configuration.uuid)).keyed(by: \.self).compactMapValues { _ in records.first } : [:]
    }

    init(displays: [Display], spacesByDisplay: [UUID: SpaceRecord.ID], activeDisplayID: Display.ID?) {
        (self.displays, self.spacesByDisplay, self.activeDisplayID) = (displays, spacesByDisplay, activeDisplayID)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.displays == rhs.displays && lhs.spacesByDisplay == rhs.spacesByDisplay && lhs.activeDisplayID == rhs.activeDisplayID && lhs.managedSpaces == rhs.managedSpaces
            && lhs.fullScreenDisplays == rhs.fullScreenDisplays && lhs.dock == rhs.dock
    }

    @concurrent public static func current(on connection: ServerConnection) async -> Self {
        let (displays, focus, layout) = await MainActor.run { (Display.screens(), NSScreen.main?.displayID, connection.spaceLayout) }
        return Self(displays, focus: focus, layout: layout, on: connection)
    }

    @concurrent private static func observed(on connection: ServerConnection, reusing accepted: @Sendable () -> [Display]) async -> Self? {
        let sampled = await MainActor.run { Display.observedScreens().map { (screens: $0, focus: NSScreen.main?.displayID, layout: connection.spaceLayout) } }
        switch sampled {
        case (let screens, let focus, let layout)?:
            var topology = Self(screens.displays, focus: focus, layout: layout, reusing: accepted(), on: connection)
            topology.observation = screens.observation
            return topology
        case nil: return nil
        }
    }

    public static func changes(on connection: ServerConnection) throws(DesktopError) -> some AsyncSequence<Self, Never> & Sendable {
        try changes(on: connection, including: AsyncStream<Void> { $0.finish() })
    }

    package static func changes(on connection: ServerConnection, including activations: some AsyncSequence<Void, Never> & Sendable) throws(DesktopError) -> some AsyncSequence<Self, Never> & Sendable {
        let system = try LoginSession.systemEvents()
        let screens = NotificationCenter.default.signals(of: NSApplication.self, for: .didChangeScreenParameters)
        let focus = NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .didActivateApplication)
        let surfaces = merge(connection.transport.spaceChanges(), Dock.changes().map { _ in () }, Display.settingChanges())
        let accepted = Mutex<[Display]>([])
        return changes(on: merge(system, merge(screens, focus), surfaces), including: activations, isCurrent: \.isCurrentAttachment) {
            let topology = await observed(on: connection) { accepted.withLock(\.self) }
            return topology.flatMap { topology in
                accepted.withLock { held in
                    let isAccepted = !Task.isCancelled && topology.isCurrent(\.isCurrentAttachment)
                    held = isAccepted ? topology.displays : held
                    return isAccepted ? topology : nil
                }
            }
        }
    }

    static func changes(
        on triggers: some AsyncSequence<Void, Never> & Sendable, including activations: some AsyncSequence<Void, Never> & Sendable = AsyncStream<Void> { $0.finish() },
        isCurrent: @escaping @Sendable (Display.Configuration) -> Bool = { _ in true }, read: @escaping @Sendable () async -> Self?
    ) -> some AsyncSequence<Self, Never> & Sendable {
        let events = chain([false].async, merge(triggers.map { _ in false }, activations.map { _ in true }))
        let opening = Reading(topology: nil, isNative: false)
        let readings = events.reductions(opening) { previous, isNative -> Reading in
            let next = await read()
            let isUsable = !Task.isCancelled && next?.isCurrent(isCurrent) == true
            return Reading(topology: isUsable ? next : nil, isNative: isNative || (previous.isNative && previous.topology == nil))
        }
        let settled = readings.filter { reading in reading.topology != nil }.removeDuplicates { previous, next in
            !next.isNative && previous.topology == next.topology && previous.topology?.observation == next.topology?.observation && previous.topology?.isCurrent(isCurrent) == true
        }
        return settled.compactMap(\.topology)
    }

    private func isCurrent(_ isCurrent: (Display.Configuration) -> Bool) -> Bool { observation?.isCurrent != false && displays.allSatisfy { isCurrent($0.configuration) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
