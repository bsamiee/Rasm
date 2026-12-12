package import CoreGraphics
package import Errors
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Desktop
internal import Synchronization
internal import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

package struct MenuBarClearance: Hashable, Sendable {
    // --- [PROPERTIES]

    package let displayID: CGDirectDisplayID
    package let menuBarHeight: Double
    package let leftOccupiedMaxX: Double
    package let rightOccupiedMinX: Double
    package let notch: Range<Double>?

    // --- [PROJECTIONS]

    package var clearSpans: [Range<Double>] { Array(RangeSet(leftOccupiedMaxX..<rightOccupiedMinX).subtracting(RangeSet(notch.map { notch in [notch] } ?? [])).ranges) }

    package var clearSpan: Range<Double>? { clearSpans.max { first, second in first.upperBound - first.lowerBound < second.upperBound - second.lowerBound } }

    package var unobstructedWidth: Double { clearSpan.map { span in span.upperBound - span.lowerBound } ?? 0 }

    // --- [INITIALIZATION]

    package init(displayID: CGDirectDisplayID, menuBarHeight: Double, leftOccupiedMaxX: Double, rightOccupiedMinX: Double, notch: Range<Double>? = nil) {
        self.displayID = displayID
        self.menuBarHeight = max(0, menuBarHeight)
        self.leftOccupiedMaxX = leftOccupiedMaxX
        self.rightOccupiedMinX = max(leftOccupiedMaxX, rightOccupiedMinX)
        self.notch = notch
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class MenuBarClearanceMonitor: Sendable {
    // --- [PROPERTIES]

    private let connection: ServerConnection
    private let messagingTimeout: Duration
    private let maximumStatusWindowWidthFraction: Double
    private let latest = Mutex<[MenuBarClearance]>([])

    // --- [INITIALIZATION]

    package init(connection: ServerConnection, messagingTimeout: Duration = .milliseconds(250), maximumStatusWindowWidthFraction: Double = 0.5) {
        self.connection = connection
        self.messagingTimeout = messagingTimeout
        self.maximumStatusWindowWidthFraction = maximumStatusWindowWidthFraction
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

    package func updates() throws(DomainError<WindowServerReason>) -> some AsyncSequence<[MenuBarClearance], any Error> & Sendable {
        let displays = try DomainError<WindowServerReason>.catching(subject: "display changes") { try Display.changes() }
        let windows = try connection.notifications(for: [.windowCreated, .windowDestroyed, .activeSpaceChanged, .frontmostApplicationChanged]).map { _ in () }
        return chain([()].async, merge(displays, windows)).buffer(policy: .bufferingLatest(1)).map { _ in await self.refresh() }.removeDuplicates()
    }
}
