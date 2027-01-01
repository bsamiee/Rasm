public import AccessibilityControl
public import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Encoding
public import IdentifiedCollections
public import Processes

// --- [TYPES] ---------------------------------------------------------------------------

public final class MenuBarClearanceMonitor: Sendable {
    private let connection: ServerConnection
    private let messagingTimeout: Duration?
    private let maximumStatusItemWidthFraction: Double

    public init(connection: ServerConnection, messagingTimeout: Duration? = nil, maximumStatusItemWidthFraction: Double = 0.5) {
        (self.connection, self.maximumStatusItemWidthFraction) = (connection, maximumStatusItemWidthFraction)
        self.messagingTimeout = messagingTimeout.map { max(ContinuousClock().minimumResolution, $0) }
    }

    public func clearances(menusOf owner: pid_t? = nil) async throws(WindowServerError) -> [MenuBarClearance] {
        let (displays, active) = await MainActor.run { (Display.screens(), NSWorkspace.shared.menuBarOwningApplication) }
        return try await measure(displays, menusOf: owner, or: active)
    }

    public func updates(
        every interval: Duration = .seconds(3), settling delay: Duration = .milliseconds(50), clock: some Clock<Duration> = ContinuousClock()
    ) throws(WindowServerError) -> some AsyncSequence<[MenuBarClearance], WindowServerError> & Sendable {
        let displays = try WindowServerError.catching { try Display.reconfigurations() }
        let fronts = try connection.notifications(for: [.activeSpaceChanged, .frontmostApplicationChanged]).map { _ in () }
        return Self.updates(on: merge(fronts, displays).mapError(WindowServerError.init), every: interval, settling: delay, clock: clock, isCurrent: \.isCurrentAttachment) { [self] in
            let sampled = await MainActor.run { Display.observedScreens().map { (screens: $0, active: NSWorkspace.shared.menuBarOwningApplication) } }
            switch sampled {
            case (let screens, let active)?:
                let values = await Result { () async throws(WindowServerError) in try await measure(screens.displays, or: active) }
                return screens.observation.isCurrent ? (screens.displays.map(\.configuration), values) : nil
            case nil: return nil
            }
        }
    }

    static func updates(
        on changes: some AsyncSequence<Void, WindowServerError> & Sendable, every interval: Duration, settling delay: Duration = .milliseconds(50), clock: some Clock<Duration>,
        isCurrent: @escaping @Sendable (Display.Configuration) -> Bool = { _ in true },
        read: @escaping @Sendable () async -> (sources: [Display.Configuration], values: Result<[MenuBarClearance], WindowServerError>)?
    ) -> some AsyncSequence<[MenuBarClearance], WindowServerError> & Sendable {
        let ticks = AsyncTimerSequence(interval: clock.pollingInterval(interval), clock: clock).map { _ in () }
        let readings = chain([()].async, merge(changes.debounce(for: delay, clock: clock), ticks)).compactMap { _ in
            let reading = await read()
            return try !Task.isCancelled && reading?.sources.allSatisfy(isCurrent) == true ? reading.map { reading in (sources: reading.sources, values: try reading.values.get()) } : nil
        }
        return readings.removeDuplicates { previous, next in previous.sources == next.sources && previous.values == next.values && previous.sources.allSatisfy(isCurrent) }.map(\.values).mapError(
            WindowServerError.init)
    }

    private func measure(_ displays: [Display], menusOf owner: pid_t? = nil, or active: NSRunningApplication?) async throws(WindowServerError) -> [MenuBarClearance] {
        let occupied: (menus: [CGRect], statusItems: [CGRect]) = try await displays.isEmpty ? ([], []) : occupancy(menusOf: owner, or: active)
        return displays.sorted { lhs, rhs in lhs.id < rhs.id }.map { display in
            let bar = display.bounds.divided(atDistance: max(0, display.usableBounds.minY - display.bounds.minY), from: .minYEdge).slice
            let limit = bar.width * maximumStatusItemWidthFraction
            let (menus, items) = (occupied.menus.filter(bar.intersects), occupied.statusItems.filter { item in item.width < limit && bar.intersects(item) })
            let (left, right) = (menus.map(\.maxX).max() ?? bar.minX, items.map(\.minX).min() ?? bar.maxX)
            return MenuBarClearance(
                displayID: display.id, displayBounds: display.bounds, menuBarHeight: bar.height, leftOccupiedMaxX: min(bar.maxX, left), rightOccupiedMinX: max(bar.minX, right),
                notch: display.notch.map { notch in notch.minX..<notch.maxX })
        }
    }

    private func occupancy(menusOf owner: pid_t?, or active: NSRunningApplication?) async throws(WindowServerError) -> (menus: [CGRect], statusItems: [CGRect]) {
        async let menus = Result { () async throws(WindowServerError) in try await menuBarItems(of: owner, or: active) }
        async let hosts = Result { () async throws(WindowServerError) in try await connection.statusItems(priority: .low, timeout: messagingTimeout) }
        let (left, status) = try await WindowServerError.combine(menus, hosts)
        try WindowServerError(status.values.map(\.failure))?.raise()
        let request = ElementSnapshotRequest(attributes: [.position, .size])
        let snapshots = await connection.accessibility.snapshots((left + status.values.flatMap(\.elements)).map { ($0, request) }, priority: .low, timeout: messagingTimeout)
        let frames = try snapshots.map { result throws(WindowServerError) in try WindowServerError.require(result.mapError(WindowServerError.init).get().frame, or: .unanswered) }
        return (Array(frames.prefix(left.count)), Array(frames.dropFirst(left.count)))
    }

    private func menuBarItems(of owner: pid_t?, or active: NSRunningApplication?) async throws(WindowServerError) -> [Element] {
        let application =
            switch (owner, active) {
            case (let pid?, _): try WindowServerError.catching { try connection.accessibility.application(pid: pid) }
            case (nil, let active?): try WindowServerError.catching { try connection.accessibility.application(active) }
            case (nil, nil): throw WindowServerError.unanswered
            }
        let bar = try await WindowServerError.require(WindowServerError.catching { try await application.menuBar(priority: .low, timeout: messagingTimeout) }, or: .unanswered)
        return try await WindowServerError.require(WindowServerError.catching { try await bar.children(priority: .low, timeout: messagingTimeout) }, or: .unanswered)
    }
}

extension ServerConnection {
    public struct StatusItems: Sendable {
        public let host: ProcessInstance?
        public let elements: [Element]
        public let failure: WindowServerError?
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IdentifiedArray where ID == CGWindowID, Element == WindowRecord {
    public var menuBarWindows: [pid_t: Set<CGWindowID>] {
        let level = CGWindowLevelForKey(.mainMenuWindow)
        return Dictionary(grouping: lazy.filter { $0.level == level }, by: \.ownerPID).mapValues { Set($0.lazy.map(\.id)) }
    }
}

extension ServerConnection {
    public func statusItems(priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil) async throws(WindowServerError) -> [pid_t: StatusItems] {
        await statusItems(in: try windows(reading: []).menuBarWindows, priority: priority, timeout: timeout)
    }

    public func statusItems(in menuBarWindows: [pid_t: Set<CGWindowID>], priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil) async -> [pid_t: StatusItems] {
        let replies = await menuBarWindows.concurrentMap(maxConcurrent: max(1, accessibility.policy.maxConcurrentRequests)) { [self] host async in
            (host.key, await statusItems(of: host.key, in: host.value, priority: priority, timeout: timeout))
        }
        return Dictionary(uniqueKeysWithValues: replies)
    }

    private func statusItems(of pid: pid_t, in requested: Set<CGWindowID>, priority: AccessibilityClient.Priority, timeout: Duration?) async -> StatusItems {
        do throws(AccessibilityError) {
            let application = try accessibility.application(pid: pid)
            let windows = await application.menuElements(.windows, priority: priority, timeout: timeout)
            let samples = await windows.elements.concurrentMap(maxConcurrent: max(1, accessibility.policy.maxConcurrentRequests)) {
                window async -> (id: CGWindowID?, items: [Element], failure: WindowServerError?) in
                do throws(AccessibilityError) {
                    let id = try await window.access(priority: priority, timeout: timeout) { raw throws(AccessibilityError) in try raw.associatedWindow() }
                    let isRequested = id.map(requested.contains) == true
                    let children: (elements: [Element], failure: WindowServerError?) = await isRequested ? window.menuElements(.children, priority: priority, timeout: timeout) : ([], nil)
                    return (isRequested ? id : nil, children.elements, children.failure)
                } catch { return (nil, [], WindowServerError(error)) }
            }
            let isMissing = !requested.isSubset(of: samples.compactMap(\.id))
            let failures = [windows.failure] + samples.map(\.failure)
            let failure = WindowServerError(failures) ?? (isMissing ? WindowServerError.unanswered : nil)
            return StatusItems(host: try application.receiver(), elements: samples.flatMap(\.items), failure: failure)
        } catch { return StatusItems(host: nil, elements: [], failure: WindowServerError(error.cause)) }
    }
}

extension Element {
    fileprivate func menuElements(_ name: NSAccessibility.Attribute, priority: AccessibilityClient.Priority, timeout: Duration?) async -> (elements: [Element], failure: WindowServerError?) {
        do throws(AccessibilityError) { return try await snapshot(.init(attributes: [name]), priority: priority, timeout: timeout).menuElements } catch { return ([], WindowServerError(error)) }
    }
}

extension ElementSnapshot where Reference == Element {
    var menuElements: (elements: [Element], failure: WindowServerError?) {
        get throws(AccessibilityError) {
            let field = try AccessibilityError.require(observations.first, or: .missing)
            let items = try AccessibilityError.require(field.observation.requiredValue().list, or: .malformed)
            let refused = items.enumerated().compactMap { index, item -> AccessibilityError? in
                switch item {
                case .element: nil
                case .unresolved, .truncated: field.referenceErrors[index] ?? .incomplete(.unavailable)
                default: .malformed
                }
            }
            let failures: [AccessibilityError] = [field.error].compactMap(\.self) + refused + unpositionedReferenceFailures[0, default: []]
            return (items.compactMap(\.element), WindowServerError(failures.map { failure in WindowServerError(failure) }))
        }
    }
}
