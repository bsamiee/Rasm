package import CoreGraphics
package import Encoding
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
package import Desktop
internal import Dispatch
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
    private let messagingTimeout: Duration
    private let settlingInterval: Duration
    private let maximumStatusWindowWidthFraction: Double
    private let latest = Mutex<[MenuBarClearance]?>(nil)
    private let samples = Broadcast<Result<[MenuBarClearance], DomainError<WindowServerReason>>>()
    private let sampling = DispatchQueue(label: "Accessibility.menuBar", qos: .utility)

    // --- [INITIALIZATION]

    package init(connection: ServerConnection, messagingTimeout: Duration = .milliseconds(250), settlingInterval: Duration = .milliseconds(50), maximumStatusWindowWidthFraction: Double = 0.5) {
        self.connection = connection
        self.messagingTimeout = max(.milliseconds(1), messagingTimeout)
        self.settlingInterval = max(.zero, settlingInterval)
        self.maximumStatusWindowWidthFraction = min(1, max(0, maximumStatusWindowWidthFraction))
    }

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
        return await withCheckedContinuation { continuation in
            sampling.async { [self] in
                let occupied = occupancy(owner: owner)
                let sampled = geometry.map { clearance(in: $0, occupied: occupied) }
                publish { _ in sampled }
                continuation.resume(returning: sampled)
            }
        }
    }

    @discardableResult package func refresh(displayID: CGDirectDisplayID, displayBounds: CGRect, menuBarHeight: CGFloat, frontmostPID: pid_t?) async -> MenuBarClearance {
        let notch = await MainActor.run { Display.workAreas().first { area in area.id == displayID }?.notchRect }
        let bar = displayBounds.divided(atDistance: min(max(0, displayBounds.height), max(0, menuBarHeight)), from: .minYEdge).slice
        let geometry = Geometry(id: displayID, bar: bar, notch: notch)
        return await withCheckedContinuation { continuation in
            sampling.async { [self] in
                let sampled = clearance(in: geometry, occupied: occupancy(owner: frontmostPID))
                publish { current in (current.filter { area in area.displayID != displayID } + [sampled]).sorted { first, second in first.displayID < second.displayID } }
                continuation.resume(returning: sampled)
            }
        }
    }

    private func publish(_ update: ([MenuBarClearance]) -> [MenuBarClearance]) {
        latest.withLock { current in
            let next = update(current ?? [])
            switch exchange(&current, with: next) != next {
            case true: samples.yield(.success(next))
            case false: break
            }
        }
    }

    private func occupancy(owner: pid_t?) -> (menus: [CGRect], statusItems: [CGRect]) {
        let timed = { [messagingTimeout] (element: AXUIElement) -> AXUIElement in
            _ = AXUIElementSetMessagingTimeout(element, Float(messagingTimeout / .seconds(1)))
            return element
        }
        let menuBar: AXUIElement? = owner.map(AXUIElementCreateApplication).map(timed).flatMap { (application: AXUIElement) -> AXUIElement? in
            application.rawAttribute(.menuBar).value.flatMap(AXUIElement.decode).map(timed)
        }
        let menus: [CGRect] = ((menuBar?.rawAttribute(.children).value as? [AnyObject]) ?? []).compactMap { (item: AnyObject) -> CGRect? in AXUIElement.decode(item).map(timed)?.frame }
        let statusLevel = CGWindowLevelForKey(.statusWindow)
        let statusItems: [CGRect] = connection.windows(reading: []).filter { window in window.level == statusLevel && window.alpha > 0 }.map(\.bounds)
        return (menus, statusItems)
    }

    private func clearance(in area: Geometry, occupied: (menus: [CGRect], statusItems: [CGRect])) -> MenuBarClearance {
        let bar = area.bar
        let left = occupied.menus.lazy.filter(bar.intersects).map(\.maxX).max() ?? bar.minX
        let right = occupied.statusItems.lazy.filter { item in item.width < bar.width * self.maximumStatusWindowWidthFraction && bar.intersects(item) }.map(\.minX).min() ?? bar.maxX
        return MenuBarClearance(
            displayID: area.id, menuBarHeight: bar.height, leftOccupiedMaxX: min(bar.maxX, left), rightOccupiedMinX: max(bar.minX, right), notch: area.notch.map { $0.minX..<$0.maxX })
    }

    package func updates(clock: some Clock<Duration> = ContinuousClock()) throws(DomainError<WindowServerReason>) -> some AsyncSequence<[MenuBarClearance], any Error> & Sendable {
        let live = try samples.stream(bufferingPolicy: .bufferingNewest(1)) { () throws(DomainError<WindowServerReason>) -> (@Sendable () -> Void)? in
            let displays = try DomainError<WindowServerReason>.catching(subject: "display changes") { try Display.changes() }
            let windows = try connection.notifications(for: [
                .windowCreated, .windowDestroyed, .windowMoved, .windowResized, .windowShown, .windowHidden, .activeSpaceChanged, .frontmostApplicationChanged
            ]).map { _ in () }
            let changes = merge(displays, windows).debounce(for: settlingInterval, clock: clock)
            let task = Task { [weak self] in
                do {
                    try await chain([()].async, changes).buffer(policy: .bufferingLatest(1)).forEach { _ in
                        try Task.checkCancellation()
                        _ = await self?.refresh()
                    }
                } catch {
                    switch Task.isCancelled {
                    case true: break
                    case false: self?.samples.yield(.failure(DomainError<WindowServerReason>(subject: "menu bar changes", error)))
                    }
                }
            }
            return { task.cancel() }
        }
        let initial = [()].async.compactMap { _ in self.latest.withLock { $0 }.map(Result<[MenuBarClearance], DomainError<WindowServerReason>>.success) }
        return chain(initial, live).map { try $0.get() }.removeDuplicates()
    }
}
