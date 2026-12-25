internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
package import CoreGraphics
package import Desktop
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class MenuBarClearanceMonitor: Sendable {
    private struct Geometry: Sendable {
        let id: CGDirectDisplayID
        let bar: CGRect
        let notch: CGRect?
    }

    private let connection: ServerConnection
    private let workers: ProcessAXWorkerPool
    private let settlingInterval: Duration
    private let maximumStatusWindowWidthFraction: Double
    private let state = Mutex<(latest: [MenuBarClearance]?, samples: ResultStream<[MenuBarClearance], WindowServerError>.Broadcast)>((nil, .init()))

    package init(connection: ServerConnection, messagingTimeout: Duration = .milliseconds(250), settlingInterval: Duration = .milliseconds(50), maximumStatusWindowWidthFraction: Double = 0.5) {
        self.connection = connection
        workers = ProcessAXWorkerPool(connectionID: connection.sharedConnectionID, policy: AXWorkerPolicy(messagingTimeout: max(.milliseconds(1), messagingTimeout)))
        self.settlingInterval = max(.zero, settlingInterval)
        self.maximumStatusWindowWidthFraction = min(1, max(0, maximumStatusWindowWidthFraction))
    }

    deinit { workers.shutdown() }

    package var clearances: [MenuBarClearance] { state.withLock { held in held.latest ?? [] } }

    @discardableResult package func refresh() async -> [MenuBarClearance] {
        let (geometry, owner) = await MainActor.run {
            (
                Display.screens().map { area in
                    Geometry(id: area.id.rawValue, bar: area.bounds.divided(atDistance: max(0, area.usableBounds.minY - area.bounds.minY), from: .minYEdge).slice, notch: area.notch)
                }.sorted { first, second in first.id < second.id }, NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
            )
        }
        let occupied = await occupancy(owner: owner)
        let sampled = geometry.map { clearance(in: $0, occupied: occupied) }
        publish { _ in sampled }
        return sampled
    }

    @discardableResult package func refresh(displayID: CGDirectDisplayID, displayBounds: CGRect, menuBarHeight: CGFloat, frontmostPID: pid_t?) async -> MenuBarClearance {
        let notch = await MainActor.run { Display.screens().first { area in area.id.rawValue == displayID }?.notch }
        let bar = displayBounds.divided(atDistance: min(max(0, displayBounds.height), max(0, menuBarHeight)), from: .minYEdge).slice
        let occupied = await occupancy(owner: frontmostPID)
        let sampled = clearance(in: Geometry(id: displayID, bar: bar, notch: notch), occupied: occupied)
        publish { current in (current.filter { area in area.displayID != displayID } + [sampled]).sorted { first, second in first.displayID < second.displayID } }
        return sampled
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

    private func clearance(in area: Geometry, occupied: (menus: [CGRect], statusItems: [CGRect])) -> MenuBarClearance {
        let bar = area.bar
        let left = occupied.menus.lazy.filter(bar.intersects).map(\.maxX).max() ?? bar.minX
        let right = occupied.statusItems.lazy.filter { item in item.width < bar.width * self.maximumStatusWindowWidthFraction && bar.intersects(item) }.map(\.minX).min() ?? bar.maxX
        return MenuBarClearance(
            displayID: area.id, menuBarHeight: bar.height, leftOccupiedMaxX: min(bar.maxX, left), rightOccupiedMinX: max(bar.minX, right), notch: area.notch.map { $0.minX..<$0.maxX })
    }

    private func publish(_ update: ([MenuBarClearance]) -> [MenuBarClearance]) {
        state.withLock { held in
            let next = update(held.latest ?? [])
            switch exchange(&held.latest, with: next) {
            case let previous? where previous == next: ()
            case .some, nil: held.samples.yield(next)
            }
        }
    }

    package func updates(clock: some Clock<Duration> = ContinuousClock()) throws(WindowServerError) -> some AsyncSequence<[MenuBarClearance], WindowServerError> & Sendable {
        let live = try state.withLock { held in held.samples }.stream(bufferingPolicy: .bufferingNewest(1)) { () throws(WindowServerError) -> (@Sendable () -> Void)? in
            let displays = try WindowServerError.catching { try Display.reconfigurations() }
            let windows = try connection.notifications(for: [
                .windowCreated, .windowDestroyed, .windowMoved, .windowResized, .windowShown, .windowHidden, .activeSpaceChanged, .frontmostApplicationChanged
            ]).map { _ in () }
            let changes = merge(windows, displays).debounce(for: settlingInterval, clock: clock)
            let task = Task { [weak self] in
                do throws(WindowServerError) {
                    try await chain([()].async.mapError(WindowServerError.init), changes).buffer(policy: .bufferingLatest(1)).forEach { _ throws(WindowServerError) in
                        _ = Task.isCancelled ? nil : await self?.refresh()
                    }
                    self?.finishUpdates()
                } catch { self?.finishUpdates(throwing: error) }
            }
            return { task.cancel() }
        }
        let initial = [()].async.compactMap { _ in self.state.withLock { held in held.latest } }
        return chain(initial.mapError(WindowServerError.init), live).removeDuplicates()
    }

    private func finishUpdates(throwing failure: WindowServerError? = nil) {
        let ended = Task.isCancelled ? nil : state.withLock { held in exchange(&held.samples, with: .init()) }
        ended?.finish(throwing: failure)
    }
}
