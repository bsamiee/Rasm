internal import AppKit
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
    private let workers: ProcessAXWorkerPool
    private let maximumStatusItemWidthFraction: Double

    public init(connection: ServerConnection, messagingTimeout: Duration = .milliseconds(250), maximumStatusItemWidthFraction: Double = 0.5) {
        (self.connection, self.maximumStatusItemWidthFraction) = (connection, maximumStatusItemWidthFraction)
        workers = ProcessAXWorkerPool(connectionID: connection.sharedConnectionID, policy: AXWorkerPolicy(messagingTimeout: max(.milliseconds(1), messagingTimeout)))
    }

    deinit { workers.shutdown() }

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
        settling interval: Duration = .milliseconds(50), clock: some Clock<Duration> = ContinuousClock()
    ) throws(WindowServerError) -> some AsyncSequence<[MenuBarClearance], WindowServerError> & Sendable {
        let displays = try WindowServerError.catching { try Display.reconfigurations() }
        let windows = try connection.notifications(for: [.windowCreated, .windowDestroyed, .windowMoved, .windowResized, .windowShown, .windowHidden, .activeSpaceChanged, .frontmostApplicationChanged]
        ).map { _ in () }
        return chain([()].async.mapError(WindowServerError.init), merge(windows, displays).debounce(for: interval, clock: clock)).map { [self] _ in await clearances() }.removeDuplicates()
    }

    private func occupancy(owner: pid_t?) async -> (menus: [CGRect], statusItems: [CGRect]) {
        let readMenus: @Sendable () async -> [CGRect] = { [self] in
            let handles = await Result { () async throws(WindowServerError) -> [AXElementHandle] in
                switch owner {
                case let pid?:
                    let worker = try workers.worker(for: pid)
                    return try await worker.perform(priority: .low) { () throws(WindowServerError) -> [AXElementHandle] in
                        let bar = worker.application.rawAttribute(.menuBar)
                        let items = try bar.answer.answered(bar.value, process: pid).flatMap(AXUIElement.decode).map { menu in worker.timed(menu).elements(.children) }
                        return try (items.flatMap { read throws(WindowServerError) in try read.answer.answered(read.elements, process: pid) } ?? []).map(AXElementHandle.init)
                    }
                case nil: return []
                }
            }
            return await frames(of: (handles[case: \.success] ?? []).map(\.element))
        }
        let readStatusItems: @Sendable () async -> [CGRect] = { [self] in await frames(of: workers.statusItems(priority: .low).values.flatMap { items in items[case: \.success] ?? [] }.map(\.element))
        }
        async let menus = readMenus()
        async let statusItems = readStatusItems()
        return await (menus, statusItems)
    }

    private func frames(of elements: [AXUIElement]) async -> [CGRect] {
        await workers.readAttributes(of: elements, attributes: [.position, .size], priority: .low).compactMap { outcome in outcome[case: \.success]?.values.frame }
    }
}
