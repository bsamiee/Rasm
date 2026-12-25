public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
public import Desktop
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public final class MenuBarClearanceMonitor: Sendable {
    private let connection: ServerConnection
    private let accessibility: AccessibilityService
    private let maximumStatusItemWidthFraction: Double

    public init(connection: ServerConnection, messagingTimeout: Duration? = nil, maximumStatusItemWidthFraction: Double = 0.5) {
        (self.connection, self.maximumStatusItemWidthFraction) = (connection, maximumStatusItemWidthFraction)
        accessibility = messagingTimeout.map { limit in AccessibilityService(connection: connection, policy: .init(messagingTimeout: max(.milliseconds(1), limit))) } ?? connection.accessibility
    }

    public func clearances(menusOf owner: pid_t? = nil) async -> [MenuBarClearance] {
        let (displays, active) = await MainActor.run { (Display.screens(), NSWorkspace.shared.menuBarOwningApplication?.processIdentifier) }
        let occupied = await occupancy(owner: owner ?? active)
        return displays.sorted { lhs, rhs in lhs.id < rhs.id }.map { display in
            let bar = display.bounds.divided(atDistance: max(0, display.usableBounds.minY - display.bounds.minY), from: .minYEdge).slice
            let left = occupied.menus.lazy.filter(bar.intersects).map(\.maxX).max() ?? bar.minX
            let right = occupied.statusItems.lazy.filter { item in item.width < bar.width * self.maximumStatusItemWidthFraction && bar.intersects(item) }.map(\.minX).min() ?? bar.maxX
            return MenuBarClearance(
                displayID: display.id, menuBarHeight: bar.height, leftOccupiedMaxX: min(bar.maxX, left), rightOccupiedMinX: max(bar.minX, right),
                notch: display.notch.map { notch in notch.minX..<notch.maxX })
        }
    }

    public func updates(
        every interval: Duration = .seconds(3), settling delay: Duration = .milliseconds(50), clock: some Clock<Duration> = ContinuousClock()
    ) throws(WindowServerError) -> some AsyncSequence<[MenuBarClearance], WindowServerError> & Sendable {
        let displays = try WindowServerError.catching { try Display.reconfigurations() }
        let fronts = try connection.notifications(for: [.activeSpaceChanged, .frontmostApplicationChanged]).map { _ in () }
        return Self.updates(on: merge(fronts, displays), every: interval, settling: delay, clock: clock) { [self] in await clearances() }
    }

    static func updates(
        on changes: some AsyncSequence<Void, WindowServerError> & Sendable, every interval: Duration, settling delay: Duration = .milliseconds(50), clock: some Clock<Duration>,
        read: @escaping @Sendable () async -> [MenuBarClearance]
    ) -> some AsyncSequence<[MenuBarClearance], WindowServerError> & Sendable {
        let ticks = AsyncTimerSequence(interval: max(.milliseconds(100), interval), clock: clock).map { _ in () }
        return chain([()].async.mapError(WindowServerError.init), merge(changes.debounce(for: delay, clock: clock), ticks)).map { _ in await read() }.removeDuplicates()
    }

    private func occupancy(owner: pid_t?) async -> (menus: [CGRect], statusItems: [CGRect]) {
        let readMenus: @Sendable () async -> [CGRect] = { [self] in
            let applications = owner.map { pid in [AXUIElementCreateApplication(pid)] } ?? []
            let bars = await accessibility.attributes([.menuBar], of: applications, priority: .low).flatMap { read in read[case: \.success]?.elements(.menuBar) ?? [] }
            let items = await accessibility.attributes([.children], of: bars, priority: .low).flatMap { read in read[case: \.success]?.elements(.children) ?? [] }
            return await frames(of: items)
        }
        let readStatusItems: @Sendable () async -> [CGRect] = { [self] in await frames(of: accessibility.statusItems(priority: .low).values.flatMap { items in items[case: \.success] ?? [] }) }
        async let menus = readMenus()
        async let statusItems = readStatusItems()
        return await (menus, statusItems)
    }

    private func frames(of elements: [AXUIElement]) async -> [CGRect] {
        await accessibility.attributes([.position, .size], of: elements, priority: .low).compactMap { read in read[case: \.success]?.values.frame }
    }
}
