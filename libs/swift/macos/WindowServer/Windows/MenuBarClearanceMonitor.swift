public import AccessibilityControl
public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
public import IdentifiedCollections
public import Processes

// --- [TYPES] ---------------------------------------------------------------------------

public final class MenuBarClearanceMonitor: Sendable {
    private let connection: ServerConnection
    private let messagingTimeout: Duration?
    private let maximumStatusItemWidthFraction: Double

    public init(connection: ServerConnection, messagingTimeout: Duration? = nil, maximumStatusItemWidthFraction: Double = 0.5) {
        (self.connection, self.maximumStatusItemWidthFraction) = (connection, maximumStatusItemWidthFraction)
        self.messagingTimeout = messagingTimeout.map { max(.milliseconds(1), $0) }
    }

    public func clearances(menusOf owner: pid_t? = nil) async -> [MenuBarClearance] { (try? await measure(menusOf: owner)) ?? [] }

    private func measure(menusOf owner: pid_t? = nil) async throws(WindowServerError) -> [MenuBarClearance] {
        let (displays, active) = await MainActor.run { (Display.screens(), NSWorkspace.shared.menuBarOwningApplication?.processIdentifier) }
        let occupied = try await occupancy(owner: owner ?? active)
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
        return Self.updates(on: merge(fronts, displays).mapError(WindowServerError.init), every: interval, settling: delay, clock: clock) { [self] () async throws(WindowServerError) in
            try await measure()
        }
    }

    static func updates(
        on changes: some AsyncSequence<Void, WindowServerError> & Sendable, every interval: Duration, settling delay: Duration = .milliseconds(50), clock: some Clock<Duration>,
        read: @escaping @Sendable () async throws(WindowServerError) -> [MenuBarClearance]
    ) -> some AsyncSequence<[MenuBarClearance], WindowServerError> & Sendable {
        let ticks = AsyncTimerSequence(interval: max(.milliseconds(100), interval), clock: clock).map { _ in () }
        let events = merge(changes.debounce(for: delay, clock: clock), ticks)
        return chain([()].async, events).map { _ in try await read() }.removeDuplicates().mapError(WindowServerError.init)
    }

    private func occupancy(owner: pid_t?) async throws(WindowServerError) -> (menus: [CGRect], statusItems: [CGRect]) {
        async let menus = Result { () async throws(WindowServerError) in
            try await WindowServerError.catching {
                let application = try owner.map { try connection.accessibility.application(pid: $0) }
                let bar = try await application?.menuBar(priority: .low, timeout: messagingTimeout)
                return try await bar?.children(priority: .low, timeout: messagingTimeout) ?? []
            }
        }
        async let hosts = Result { () async throws(WindowServerError) in try await connection.statusItems(priority: .low, timeout: messagingTimeout) }
        let (left, status) = try await WindowServerError.combine(menus, hosts)
        let right: [Element] =
            switch WindowServerError(status.values.map(\.failure)) {
            case let failure?: throw failure
            case nil: status.values.flatMap(\.elements)
            }
        let request = ElementSnapshotRequest(attributes: [.position, .size])
        let snapshots = await connection.accessibility.snapshots((left + right).map { ($0, request) }, priority: .low, timeout: messagingTimeout)
        let frames = try snapshots.map { result throws(WindowServerError) in
            switch try result.mapError(WindowServerError.init).get().frame {
            case let frame?: frame
            case nil: throw .unanswered
            }
        }
        return (Array(frames.prefix(left.count)), Array(frames.dropFirst(left.count)))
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
    public struct StatusItems: Sendable {
        public let host: ProcessInstance?
        public let elements: [Element]
        public let failure: WindowServerError?
    }

    public func statusItems(priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil) async throws(WindowServerError) -> [pid_t: StatusItems] {
        await statusItems(in: try windows(reading: []).menuBarWindows, priority: priority, timeout: timeout)
    }

    public func statusItems(in menuBarWindows: [pid_t: Set<CGWindowID>], priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil) async -> [pid_t: StatusItems] {
        let hosts = menuBarWindows.keys.compactMap(NSRunningApplication.init(processIdentifier:))
        let width = max(1, accessibility.policy.maxConcurrentRequests)
        let replies = await hosts.concurrentMap(maxConcurrent: width) { [accessibility] running async -> (pid_t, StatusItems) in
            let pid = running.processIdentifier
            let requested = menuBarWindows[pid, default: []]
            do throws(AccessibilityError) {
                let application = try accessibility.application(running)
                let windows = await application.menuElements(.windows, priority: priority, timeout: timeout)
                let samples = await windows.elements.concurrentMap(maxConcurrent: width) { window async -> (id: CGWindowID?, items: [Element], failure: WindowServerError?) in
                    do throws(AccessibilityError) {
                        let number = try await window.access(priority: priority, timeout: timeout) { raw throws(AccessibilityError) in try raw.associatedWindow() }
                        switch number {
                        case let id? where requested.contains(id):
                            let children = await window.menuElements(.children, priority: priority, timeout: timeout)
                            return (id, children.elements, children.failure)
                        default: return (nil, [], nil)
                        }
                    } catch { return (nil, [], WindowServerError(error)) }
                }
                let host = try application.receiver()
                let missing = requested.subtracting(samples.compactMap(\.id))
                let failure = WindowServerError([windows.failure] + samples.map(\.failure)) ?? missing.first.map { _ in WindowServerError.unanswered }
                return (pid, StatusItems(host: host, elements: samples.flatMap(\.items), failure: failure))
            } catch { return (pid, StatusItems(host: nil, elements: [], failure: WindowServerError(error))) }
        }
        return Dictionary(uniqueKeysWithValues: replies)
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
            let value = try (observations.first?.observation ?? .missing).requiredValue(process: id.process?.pid)
            let elements = value.elements
            let failures = referenceFailures[0, default: []].map(WindowServerError.init)
            return switch value {
            case .list(let values) where values.count == elements.count + failures.count: (elements, WindowServerError(failures))
            default: (elements, WindowServerError(AccessibilityError.malformed).adding(failures))
            }
        }
    }
}
