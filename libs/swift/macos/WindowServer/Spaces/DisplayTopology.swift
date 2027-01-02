internal import Algorithms
internal import AppKit
public import AsyncAlgorithms
internal import CasePathsCore
internal import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
internal import Host
internal import MacOSSPI
internal import MemberwiseInit
public import Processes
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.internal) public struct DisplayTopology: Equatable, Sendable {
    public let displays: [Display]
    public let spacesByDisplay: [UUID: SpaceRecord.ID]
    public let activeDisplayID: Display.ID?
    @Init(default: [:]) public let managedSpaces: [UUID: [SpaceRecord.ID]]
    @Init(default: []) public let fullScreenDisplays: Set<UUID>
    @Init(default: nil) public let dock: ProcessInstance?
    @Init(default: nil) package let observation: Display.Observation?

    private init(
        _ screens: [Display], focus: Display.ID?, layout: SpaceLayout, matching kinds: Set<SpaceRecord.Kind>, observation: Display.Observation? = nil, reusing accepted: [Display] = [],
        on connection: ServerConnection
    ) {
        self.observation = observation
        let strips = screens.contains { $0.stageManagerEdge != nil } ? connection.stageManagerWindows : nil
        displays =
            strips.map { strips in
                screens.map { screen in
                    let prior = accepted.first { display in
                        display.configuration == screen.configuration && display.stageManagerEdge == screen.stageManagerEdge && display.configuration.isCurrentAttachment
                    }
                    return screen.measuring(stageManagerWindows: strips, last: prior?.stageManagerExtent)
                }
            } ?? screens
        let focused = displays.first { display in display.id == focus && display.isUsable }?.id
        activeDisplayID = focused ?? CGEvent(source: nil).flatMap { [displays] event in displays.display(at: event.location)?.id }
        let records = connection.managedDisplays()
        let spaces = { (record: ManagedDisplayRecord) in (current: record.activation.current, managed: record.spaceIDs(matching: kinds), fullScreen: record.showsFullScreenSpace) }
        let registered = Set(displays.lazy.compactMap(\.configuration.registeredUUID))
        let shared = (try? layout.display(in: records)).map(spaces)
        let surfaces: [UUID: (current: SpaceRecord.ID?, managed: [SpaceRecord.ID], fullScreen: Bool)?] =
            switch layout {
            case .separate: Dictionary(records.lazy.filter { registered.contains($0.displayUUID) }.map { ($0.displayUUID, Optional(spaces($0))) }) { _, _ in nil }
            case .shared: Dictionary(displays.lazy.map { ($0.configuration.uuid, shared) }) { first, _ in first }
            }
        spacesByDisplay = surfaces.compactMapValues { $0?.current }
        managedSpaces = surfaces.compactMapValues { $0?.managed }
        fullScreenDisplays = Set(surfaces.lazy.compactMap { $0.value?.fullScreen == true ? $0.key : nil })
        dock = Dock.process
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.displays == rhs.displays && lhs.spacesByDisplay == rhs.spacesByDisplay && lhs.activeDisplayID == rhs.activeDisplayID && lhs.managedSpaces == rhs.managedSpaces
            && lhs.fullScreenDisplays == rhs.fullScreenDisplays && lhs.dock == rhs.dock
    }

    @concurrent public static func current(
        on connection: ServerConnection, matching kinds: Set<SpaceRecord.Kind> = [.desktop], bezelRadii: @MainActor @Sendable (Display.ID) -> BezelRadii = { _ in .zero }
    ) async -> Self {
        let (displays, focus, layout) = await MainActor.run { (Display.screens(bezelRadii: bezelRadii), NSScreen.main?.displayID, connection.spaceLayout) }
        return Self(displays, focus: focus, layout: layout, matching: kinds, on: connection)
    }

    public static func changes(
        on connection: ServerConnection, matching kinds: Set<SpaceRecord.Kind> = [.desktop], bezelRadii: @escaping @MainActor @Sendable (Display.ID) -> BezelRadii = { _ in .zero },
        including activations: some AsyncSequence<Void, Never> & Sendable = EmptyCollection<Void>().async
    ) throws(DesktopError) -> some AsyncSequence<Self, Never> & Sendable {
        let system = try LoginSession.systemEvents()
        let screens = NotificationCenter.default.signals(of: NSApplication.self, for: .didChangeScreenParameters)
        let focus = NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .didActivateApplication)
        let surfaces = merge(connection.transport.spaceChanges(), Dock.changes().map { _ in () }, Display.settingChanges())
        return readings(on: merge(system, merge(screens, focus), surfaces), including: activations, isCurrent: \.isCurrentAttachment) { @concurrent accepted in
            let sampled = await MainActor.run { Display.observedScreens(bezelRadii: bezelRadii).map { (screens: $0, focus: NSScreen.main?.displayID, layout: connection.spaceLayout) } }
            return sampled.map { screens, focus, layout in Self(screens.displays, focus: focus, layout: layout, matching: kinds, observation: screens.observation, reusing: accepted, on: connection) }
        }
    }

    static func changes(
        on triggers: some AsyncSequence<Void, Never> & Sendable, including activations: some AsyncSequence<Void, Never> & Sendable = EmptyCollection<Void>().async,
        isCurrent: @escaping @Sendable (Display.Configuration) -> Bool = { _ in true }, read: @escaping @Sendable () async -> Self?
    ) -> some AsyncSequence<Self, Never> & Sendable { readings(on: triggers, including: activations, isCurrent: isCurrent) { _ in await read() } }

    private static func readings(
        on triggers: some AsyncSequence<Void, Never> & Sendable, including activations: some AsyncSequence<Void, Never> & Sendable, isCurrent: @escaping @Sendable (Display.Configuration) -> Bool,
        read: @escaping @Sendable ([Display]) async -> Self?
    ) -> some AsyncSequence<Self, Never> & Sendable {
        let events = chain(CollectionOfOne(false).async, merge(triggers.map { _ in false }, activations.map { _ in true }))
        let opening: (accepted: [Display], topology: Self?, native: Bool) = ([], nil, false)
        let readings = events.reductions(opening) { previous, native in
            let next = await read(previous.accepted)
            let current = !Task.isCancelled && next?.isCurrent(isCurrent) == true ? next : nil
            return (accepted: current?.displays ?? previous.accepted, topology: current, native: native || previous.native && previous.topology == nil)
        }
        return readings.filter { $0.topology != nil }.removeDuplicates { previous, next in
            !next.native && previous.topology == next.topology && previous.topology?.observation == next.topology?.observation && previous.topology?.isCurrent(isCurrent) == true
        }.compactMap(\.topology)
    }

    private func isCurrent(_ isCurrent: (Display.Configuration) -> Bool) -> Bool { observation?.isCurrent != false && displays.allSatisfy { isCurrent($0.configuration) } }
}

public enum Dock: Sendable {
    public static var process: ProcessInstance? {
        NSRunningApplication.runningApplications(withBundleIdentifier: DOCK_BUNDLE_IDENTIFIER).lazy.filter { !$0.isTerminated }.firstNonNil { try? ProcessInstance(of: $0.processIdentifier) }
    }

    public static func changes() -> some AsyncSequence<ProcessInstance?, Never> & Sendable {
        let notifications = NSWorkspace.shared.notificationCenter
        return merge(notifications.signals(of: NSWorkspace.self, for: .didLaunchApplication), notifications.signals(of: NSWorkspace.self, for: .didTerminateApplication)).map { process }
            .removeDuplicates()
    }

    public enum Overview: String, CaseIterable, Sendable {
        case missionControl = "com.apple.expose.awake"
        case applicationWindows = "com.apple.expose.front.awake"
        case desktop = "com.apple.showdesktop.awake"
    }

    public static func show(_ overview: Overview) throws(WindowServerError) { try WindowServerError.require(CoreDockSendNotification(overview.rawValue as CFString, options: 0) == 0, .refused) }
}
