public import Errors
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreFoundation
public import CoreGraphics
internal import Desktop
internal import Foundation
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct MenuBarClearance: Equatable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let displayID: UInt32
    public let menuBarHeight: Double
    public let leftOccupiedMaxX: Double
    public let rightOccupiedMinX: Double
    public let notch: ClosedRange<Double>?

    // --- [PROJECTIONS]

    public var unobstructedWidth: Double {
        clearSpan.map { span in span.upperBound - span.lowerBound } ?? 0
    }

    public var clearSpan: ClosedRange<Double>? {
        clearSpans.max { first, second in
            first.upperBound - first.lowerBound < second.upperBound - second.lowerBound
        }
    }

    public var clearSpans: [ClosedRange<Double>] {
        guard leftOccupiedMaxX < rightOccupiedMinX else { return [] }
        let remaining = leftOccupiedMaxX...rightOccupiedMinX
        guard let notch, remaining.overlaps(notch) else { return [remaining] }
        let leftEnd = min(notch.lowerBound, rightOccupiedMinX)
        let rightStart = max(notch.upperBound, leftOccupiedMaxX)
        let pairs: [(Double, Double)] = [(leftOccupiedMaxX, leftEnd), (rightStart, rightOccupiedMinX)]
        return pairs.compactMap { start, end in start < end ? start...end : nil }
    }

    // --- [INITIALIZATION]

    public init(
        displayID: UInt32,
        menuBarHeight: Double,
        leftOccupiedMaxX: Double,
        rightOccupiedMinX: Double,
        notch: ClosedRange<Double>? = nil,
    ) {
        self.displayID = displayID
        self.menuBarHeight = max(0, menuBarHeight)
        self.leftOccupiedMaxX = leftOccupiedMaxX
        self.rightOccupiedMinX = max(leftOccupiedMaxX, rightOccupiedMinX)
        self.notch = notch
    }
}

public struct MenuBarClearancePolicy: Equatable, Sendable {
    public let debounceInterval: Duration
    public let messagingTimeout: Float
    public let maximumStatusWindowWidthFraction: Double

    public init(
        debounceInterval: Duration = .milliseconds(50),
        messagingTimeout: Float = 0.25,
        maximumStatusWindowWidthFraction: Double = 0.5,
    ) {
        self.debounceInterval = max(.zero, debounceInterval)
        self.messagingTimeout = max(0, messagingTimeout)
        self.maximumStatusWindowWidthFraction = min(1, max(0, maximumStatusWindowWidthFraction))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class MenuBarClearanceMonitor<ClockType: Clock & Sendable>: Sendable where ClockType.Duration == Duration {
    // --- [PROPERTIES]

    private let sampler: @Sendable (UInt32, CGRect, Double, pid_t?) async -> MenuBarClearance
    private let clock: ClockType
    private let debounceInterval: Duration
    private let makeTriggers: @Sendable () throws(DomainError<WindowServerReason>) -> AsyncThrowingStream<Void, any Error>
    private let latest = Mutex<MenuBarClearance?>(nil)
    private let broadcast = Broadcast<MenuBarClearance>()

    // --- [INITIALIZATION]

    public convenience init(
        connection: ServerConnection,
        catalog: WindowCatalog? = nil,
        policy: MenuBarClearancePolicy = .init(),
    ) where ClockType == ContinuousClock {
        let resolvedCatalog = catalog ?? WindowCatalog(connection: connection)
        self.init(
            sampler: Self.liveSampler(catalog: resolvedCatalog, policy: policy),
            clock: ContinuousClock(),
            policy: policy,
            triggers: Self.liveTriggers(connection: connection),
        )
    }

    package init(
        sampler: @escaping @Sendable (UInt32, CGRect, Double, pid_t?) async -> MenuBarClearance,
        clock: ClockType,
        policy: MenuBarClearancePolicy = .init(),
        triggers: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> AsyncThrowingStream<Void, any Error> = { AsyncThrowingStream { continuation in continuation.finish() } },
    ) {
        self.sampler = sampler
        self.clock = clock
        self.debounceInterval = policy.debounceInterval
        makeTriggers = triggers
    }

    package static func liveSampler(catalog: WindowCatalog, policy: MenuBarClearancePolicy) -> @Sendable (UInt32, CGRect, Double, pid_t?) async -> MenuBarClearance {
        { displayID, displayBounds, menuBarHeight, frontmostPID in
            let notch = await MainActor.run { Display.workAreas().first { area in area.id == displayID }?.notchRect }
            let leftMax = frontmostPID.map { pid in rightmostAppMenuItemX(for: pid, displayBounds: displayBounds, timeoutSeconds: policy.messagingTimeout) } ?? displayBounds.minX
            let rightMin = leftmostControlCenterItemX(displayBounds: displayBounds, catalog: catalog, policy: policy) ?? displayBounds.maxX
            return MenuBarClearance(
                displayID: displayID,
                menuBarHeight: menuBarHeight,
                leftOccupiedMaxX: max(displayBounds.minX, leftMax),
                rightOccupiedMinX: min(displayBounds.maxX, max(leftMax, rightMin)),
                notch: notch.map { rect in Double(rect.minX)...Double(rect.maxX) },
            )
        }
    }

    // --- [SAMPLING]

    public var latestClearance: MenuBarClearance? {
        latest.withLock { current in current }
    }

    @discardableResult
    @concurrent public func refresh(
        displayID: UInt32,
        displayBounds: CGRect,
        menuBarHeight: Double,
        frontmostPID: pid_t?,
    ) async -> MenuBarClearance {
        let sampled = await sampler(displayID, displayBounds, menuBarHeight, frontmostPID)
        let changed = latest.withLock { current in exchange(&current, with: sampled) != sampled }
        if changed { broadcast.yield(sampled) }
        return sampled
    }

    public func updates(
        provider: @escaping @Sendable () -> (displayID: UInt32, displayBounds: CGRect, menuBarHeight: Double, frontmostPID: pid_t?)?
    ) throws(DomainError<WindowServerReason>) -> AsyncThrowingStream<MenuBarClearance, any Error> {
        let interval = debounceInterval
        let clock = clock
        let triggers = try makeTriggers()
        let values = broadcast.stream(bufferingPolicy: .bufferingNewest(1))
        return AsyncThrowingStream { continuation in
            let task = Task { [weak self] in
                do {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        defer { group.cancelAll() }
                        group.addTask { [weak self] in
                            for try await _ in triggers.debounce(for: interval, clock: clock) {
                                guard !Task.isCancelled, let self else { break }
                                guard let input = provider() else { continue }
                                await refresh(
                                    displayID: input.displayID,
                                    displayBounds: input.displayBounds,
                                    menuBarHeight: input.menuBarHeight,
                                    frontmostPID: input.frontmostPID,
                                )
                            }
                        }
                        group.addTask {
                            for await value in values { continuation.yield(value) }
                        }
                        _ = try await group.next()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    // --- [TRIGGERS]

    private static func openDisplayChanges() throws(DomainError<WindowServerReason>) -> AsyncStream<Void> {
        do {
            return try Display.changes()
        } catch {
            throw DomainError<WindowServerReason>(subject: "display changes", reason: .foundation(error as NSError))
        }
    }

    private static func liveTriggers(connection: ServerConnection) -> @Sendable () throws(DomainError<WindowServerReason>) -> AsyncThrowingStream<Void, any Error> {
        { () throws(DomainError<WindowServerReason>) in
            let displayStream = try openDisplayChanges()
            let windowEvents = try connection.notifications(
                for: [.windowMoved, .windowResized, .windowCreated, .windowDestroyed, .activeSpaceChanged]
            ).map { _ in () }
            return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
                let task = Task {
                    for await _ in merge(workspaceActivationChanges(), displayStream, windowEvents) {
                        guard !Task.isCancelled else { break }
                        continuation.yield(())
                    }
                    continuation.finish()
                }
                continuation.onTermination = { @Sendable _ in
                    task.cancel()
                }
            }
        }
    }

    private static func workspaceActivationChanges() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let workspace = NSWorkspace.shared
            let center = workspace.notificationCenter
            let token = center.addObserver(
                of: workspace,
                for: NSWorkspace.DidActivateApplicationMessage.self,
            ) { _ in
                continuation.yield(())
            }
            continuation.onTermination = { @Sendable _ in
                center.removeObserver(token)
            }
        }
    }

    // --- [GEOMETRY]

    private static func rightmostAppMenuItemX(for pid: pid_t, displayBounds: CGRect, timeoutSeconds: Float) -> Double {
        let app = AXUIElementCreateApplication(pid)
        _ = app.setMessagingTimeout(timeoutSeconds)
        guard let menuBar = app.rawAttribute(.menuBar).value.flatMap(AXUIElement.decode) else {
            return displayBounds.minX
        }
        let children = (menuBar.rawAttribute(.children).value as? [AnyObject] ?? []).compactMap { candidate in
            AXUIElement.decode(candidate as CFTypeRef)
        }
        return children.lazy
            .compactMap(\.frame)
            .filter { frame in displayBounds.intersects(frame) }
            .map { frame in Double(frame.maxX) }
            .max() ?? Double(displayBounds.minX)
    }

    private static func leftmostControlCenterItemX(displayBounds: CGRect, catalog: WindowCatalog, policy: MenuBarClearancePolicy) -> Double? {
        let statusLevel = Int32(CGWindowLevelForKey(.statusWindow))
        return catalog.allWindows(options: []).lazy
            .filter { window in
                window.level == statusLevel
                    && window.alpha > 0
                    && displayBounds.intersects(window.bounds)
                    && window.bounds.width < displayBounds.width * policy.maximumStatusWindowWidthFraction
            }
            .map { window in Double(window.bounds.minX) }
            .min()
    }
}
