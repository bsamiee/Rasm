internal import CoreGraphics
package import Encoding
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
package import Desktop
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class MenuBarClearanceMonitor: Sendable {
    // --- [PROPERTIES]

    private let connection: ServerConnection
    private let messagingTimeout: Duration
    private let settlingInterval: Duration
    private let maximumStatusWindowWidthFraction: Double
    private let latest = Mutex<[MenuBarClearance]>([])

    // --- [INITIALIZATION]

    package init(connection: ServerConnection, messagingTimeout: Duration = .milliseconds(250), settlingInterval: Duration = .milliseconds(100), maximumStatusWindowWidthFraction: Double = 0.5) {
        self.connection = connection
        self.messagingTimeout = max(.milliseconds(1), messagingTimeout)
        self.settlingInterval = max(.zero, settlingInterval)
        self.maximumStatusWindowWidthFraction = min(1, max(0, maximumStatusWindowWidthFraction))
    }

    // --- [SAMPLING]

    package var clearances: [MenuBarClearance] { latest.withLock { current in current } }

    @discardableResult @concurrent package func refresh() async -> [MenuBarClearance] {
        let (areas, owner): ([Display.WorkArea], pid_t?) = await MainActor.run { (Display.workAreas(), NSWorkspace.shared.menuBarOwningApplication?.processIdentifier) }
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
        let sampled: [MenuBarClearance] = areas.map { (area: Display.WorkArea) -> MenuBarClearance in
            let bar: CGRect = area.bounds.divided(atDistance: area.usableBounds.minY - area.bounds.minY, from: .minYEdge).slice
            let left: CGFloat = menus.filter(bar.intersects).map(\.maxX).max() ?? bar.minX
            let right: CGFloat = statusItems.filter { (item: CGRect) -> Bool in item.width < bar.width * maximumStatusWindowWidthFraction && bar.intersects(item) }.map(\.minX).min() ?? bar.maxX
            return MenuBarClearance(
                displayID: area.id, menuBarHeight: bar.height, leftOccupiedMaxX: left, rightOccupiedMinX: right,
                notch: area.notchRect.map { (notch: CGRect) -> Range<Double> in notch.minX..<notch.maxX })
        }
        latest.withLock { current in current = sampled }
        return sampled
    }

    package func updates(clock: some Clock<Duration> = ContinuousClock()) throws(DomainError<WindowServerReason>) -> some AsyncSequence<[MenuBarClearance], any Error> & Sendable {
        let displays = try DomainError<WindowServerReason>.catching(subject: "display changes") { try Display.changes() }
        let windows = try connection.notifications(for: [.windowCreated, .windowDestroyed, .windowMoved, .windowResized, .windowShown, .windowHidden, .activeSpaceChanged, .frontmostApplicationChanged]
        ).map { _ in () }
        let changes = merge(displays, windows).debounce(for: settlingInterval, clock: clock)
        return chain([()].async, changes).buffer(policy: .bufferingLatest(1)).map { _ in await self.refresh() }.removeDuplicates()
    }
}
