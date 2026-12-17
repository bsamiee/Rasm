internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
package import CoreGraphics
package import Desktop
internal import Encoding
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class MenuBarClearanceMonitor: Sendable {
    // --- [PROPERTIES]

    private struct Geometry: Sendable {
        let id: CGDirectDisplayID
        let bar: CGRect
        let notch: CGRect?
    }

    private let connection: ServerConnection
    private let workers: ProcessAXWorkerPool
    private let settlingInterval: Duration
    private let maximumStatusWindowWidthFraction: Double
    private let latest = Mutex<[MenuBarClearance]?>(nil)
    private let samples = Broadcast<Result<[MenuBarClearance], WindowServerError>>()

    // --- [INITIALIZATION]

    package init(connection: ServerConnection, messagingTimeout: Duration = .milliseconds(250), settlingInterval: Duration = .milliseconds(50), maximumStatusWindowWidthFraction: Double = 0.5) {
        self.connection = connection
        workers = ProcessAXWorkerPool(connectionID: connection.sharedConnectionID, policy: AXWorkerPolicy(messagingTimeout: max(.milliseconds(1), messagingTimeout)))
        self.settlingInterval = max(.zero, settlingInterval)
        self.maximumStatusWindowWidthFraction = min(1, max(0, maximumStatusWindowWidthFraction))
    }

    deinit { workers.shutdown() }

    // --- [SAMPLING]

    package var clearances: [MenuBarClearance] { latest.withLock { $0 ?? [] } }

    @discardableResult package func refresh() async -> [MenuBarClearance] {
        let (geometry, owner) = await MainActor.run {
            (
                Display.workAreas().map { area in
                    Geometry(id: area.id, bar: area.bounds.divided(atDistance: max(0, area.usableBounds.minY - area.bounds.minY), from: .minYEdge).slice, notch: area.notchRect)
                }.sorted { first, second in first.id < second.id }, NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
            )
        }
        let occupied = await occupancy(owner: owner)
        let sampled = geometry.map { clearance(in: $0, occupied: occupied) }
        publish { _ in sampled }
        return sampled
    }

    @discardableResult package func refresh(displayID: CGDirectDisplayID, displayBounds: CGRect, menuBarHeight: CGFloat, frontmostPID: pid_t?) async -> MenuBarClearance {
        let notch = await MainActor.run { Display.workAreas().first { area in area.id == displayID }?.notchRect }
        let bar = displayBounds.divided(atDistance: min(max(0, displayBounds.height), max(0, menuBarHeight)), from: .minYEdge).slice
        let occupied = await occupancy(owner: frontmostPID)
        let sampled = clearance(in: Geometry(id: displayID, bar: bar, notch: notch), occupied: occupied)
        publish { current in (current.filter { area in area.displayID != displayID } + [sampled]).sorted { first, second in first.displayID < second.displayID } }
        return sampled
    }

    private func publish(_ update: ([MenuBarClearance]) -> [MenuBarClearance]) {
        latest.withLock { current in
            let next = update(current ?? [])
            switch exchange(&current, with: next) {
            case let previous? where previous == next: ()
            case .some, nil: samples.yield(.success(next))
            }
        }
    }

    private func occupancy(owner: pid_t?) async -> (menus: [CGRect], statusItems: [CGRect]) {
        let readMenus: @Sendable () async -> [CGRect] = { [self] in
            let handles: [AXElementHandle] =
                switch owner.flatMap({ pid in Result { () throws(WindowServerError) in try workers.worker(for: pid) } }) {
                case .success(let worker)?:
                    await worker.perform(priority: .low) {
                        let items = worker.application.rawAttribute(.menuBar).value.flatMap(AXUIElement.decode).map(worker.timed)?.elements(.children).elements ?? []
                        return items.map(AXElementHandle.init)
                    }.value ?? []
                case .failure?, nil: []
                }
            return await frames(of: handles.map(\.element))
        }
        let readStatusItems: @Sendable () async -> [CGRect] = { [self] in
            let groups: [[AXElementHandle]] = await ServerConnection.statusItemHosts.concurrentMap { [workers] entry -> [AXElementHandle] in
                let (host, bars) = (entry.key, entry.value)
                return switch Result(catching: { () throws(WindowServerError) in try workers.worker(for: host) }) {
                case .success(let worker):
                    await worker.perform(priority: .low) {
                        let windows = worker.application.elements(.windows).elements ?? []
                        let matched = windows.filter { window in window.drawingWindowID.map(bars.contains) == true }
                        return matched.flatMap { window in worker.timed(window).elements(.children).elements ?? [] }.map(AXElementHandle.init)
                    }.value ?? []
                case .failure: []
                }
            }
            return await frames(of: groups.joined().map(\.element))
        }
        async let menus = readMenus()
        async let statusItems = readStatusItems()
        return await (menus, statusItems)
    }

    private func frames(of elements: [AXUIElement]) async -> [CGRect] {
        await workers.readAttributes(of: elements, attributes: [.position, .size], priority: .low).compactMap { outcome in outcome.value?.values.frame }
    }

    private func clearance(in area: Geometry, occupied: (menus: [CGRect], statusItems: [CGRect])) -> MenuBarClearance {
        let bar = area.bar
        let left = occupied.menus.lazy.filter(bar.intersects).map(\.maxX).max() ?? bar.minX
        let right = occupied.statusItems.lazy.filter { item in item.width < bar.width * self.maximumStatusWindowWidthFraction && bar.intersects(item) }.map(\.minX).min() ?? bar.maxX
        return MenuBarClearance(
            displayID: area.id, menuBarHeight: bar.height, leftOccupiedMaxX: min(bar.maxX, left), rightOccupiedMinX: max(bar.minX, right), notch: area.notch.map { $0.minX..<$0.maxX })
    }

    package func updates(clock: some Clock<Duration> = ContinuousClock()) throws(WindowServerError) -> some AsyncSequence<[MenuBarClearance], WindowServerError> & Sendable {
        let live = try samples.stream(bufferingPolicy: .bufferingNewest(1)) { () throws(WindowServerError) -> (@Sendable () -> Void)? in
            let displays = try WindowServerError.catching { try Display.changes() }
            let windows = try connection.notifications(for: [
                .windowCreated, .windowDestroyed, .windowMoved, .windowResized, .windowShown, .windowHidden, .activeSpaceChanged, .frontmostApplicationChanged
            ]).map { _ in () }
            let changes = merge(displays, windows).debounce(for: settlingInterval, clock: clock)
            let task = Task { [weak self] in
                let outcome = await Result { () async throws(any Error) in
                    try await chain([()].async, changes).buffer(policy: .bufferingLatest(1)).forEach { _ in
                        try Task.checkCancellation()
                        _ = await self?.refresh()
                    }
                }
                switch outcome {
                case .success: ()
                case .failure where Task.isCancelled: ()
                case .failure(let error): self?.samples.yield(.failure(WindowServerError(error)))
                }
            }
            return { task.cancel() }
        }
        let initial = [()].async.compactMap { _ in self.latest.withLock { $0 }.map(Result<[MenuBarClearance], WindowServerError>.success) }
        return chain(initial, live).map { try $0.get() }.removeDuplicates().mapError(WindowServerError.init)
    }
}
