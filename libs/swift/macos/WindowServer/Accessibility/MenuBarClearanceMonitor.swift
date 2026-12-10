internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CoreFoundation
public import CoreGraphics
internal import Foundation
internal import Synchronization
public import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct MenuBarClearance: Equatable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let displayID: DisplayID
    public let menuBarHeight: Double
    public let leftOccupiedMaxX: Double
    public let rightOccupiedMinX: Double

    // --- [PROJECTIONS]

    public var unobstructedWidth: Double {
        max(0, rightOccupiedMinX - leftOccupiedMaxX)
    }

    public var clearSpan: ClosedRange<Double>? {
        leftOccupiedMaxX < rightOccupiedMinX ? leftOccupiedMaxX...rightOccupiedMinX : nil
    }

    // --- [INITIALIZATION]

    public init(
        displayID: DisplayID,
        menuBarHeight: Double,
        leftOccupiedMaxX: Double,
        rightOccupiedMinX: Double,
    ) {
        self.displayID = displayID
        self.menuBarHeight = max(0, menuBarHeight)
        self.leftOccupiedMaxX = leftOccupiedMaxX
        self.rightOccupiedMinX = max(leftOccupiedMaxX, rightOccupiedMinX)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class MenuBarClearanceMonitor<ClockType: Clock & Sendable>: Sendable where ClockType.Duration == Duration {
    // --- [TYPES]

    package typealias Sampler = @Sendable (DisplayID, CGRect, Double, pid_t?) -> MenuBarClearance

    private struct MonitorState: Sendable {
        var latest: MenuBarClearance?
        var subscribers: [UInt: @Sendable (MenuBarClearance) -> Void] = [:]
        var nextToken: UInt = 1
    }

    // --- [PROPERTIES]

    private let sampler: Sampler
    private let clock: ClockType
    private let pollInterval: Duration
    private let state = Mutex(MonitorState())

    // --- [INITIALIZATION]

    public convenience init(pollInterval: Duration = .milliseconds(500)) where ClockType == ContinuousClock {
        self.init(sampler: Self.liveSampler(timeoutSeconds: 0.25), clock: ContinuousClock(), pollInterval: pollInterval)
    }

    package init(
        sampler: @escaping Sampler,
        clock: ClockType,
        pollInterval: Duration = .milliseconds(500),
    ) {
        self.sampler = sampler
        self.clock = clock
        self.pollInterval = pollInterval
    }

    package static func liveSampler(timeoutSeconds: Float = 0.25) -> Sampler {
        { displayID, displayBounds, menuBarHeight, frontmostPID in
            let leftMax = frontmostPID.map { pid in rightmostAppMenuItemX(for: pid, displayBounds: displayBounds, timeoutSeconds: timeoutSeconds) } ?? displayBounds.minX
            let rightMin = leftmostControlCenterItemX(displayBounds: displayBounds) ?? displayBounds.maxX
            return MenuBarClearance(
                displayID: displayID,
                menuBarHeight: menuBarHeight,
                leftOccupiedMaxX: max(displayBounds.minX, leftMax),
                rightOccupiedMinX: min(displayBounds.maxX, max(leftMax, rightMin)),
            )
        }
    }

    // --- [SAMPLING]

    public var latestClearance: MenuBarClearance? {
        state.withLock { current in current.latest }
    }

    @discardableResult
    public func refresh(
        displayID: DisplayID,
        displayBounds: CGRect,
        menuBarHeight: Double,
        frontmostPID: pid_t?,
    ) -> MenuBarClearance {
        let sampled = sampler(displayID, displayBounds, menuBarHeight, frontmostPID)
        let handlers = state.withLock { current -> [@Sendable (MenuBarClearance) -> Void] in
            guard current.latest != sampled else { return [] }
            current.latest = sampled
            return Array(current.subscribers.values)
        }
        for handler in handlers {
            handler(sampled)
        }
        return sampled
    }

    public func updates(
        provider: @escaping @Sendable () -> (displayID: DisplayID, displayBounds: CGRect, menuBarHeight: Double, frontmostPID: pid_t?)?
    ) -> AsyncStream<MenuBarClearance> {
        let interval = pollInterval
        let clock = clock
        return AsyncStream { continuation in
            let token = state.withLock { current -> UInt in
                let assigned = current.nextToken
                current.nextToken &+= 1
                current.subscribers[assigned] = { value in
                    continuation.yield(value)
                }
                return assigned
            }
            let task = Task { [weak self] in
                for await _ in AsyncTimerSequence(interval: interval, clock: clock) {
                    guard !Task.isCancelled, let self else { break }
                    if let input = provider() {
                        _ = refresh(
                            displayID: input.displayID,
                            displayBounds: input.displayBounds,
                            menuBarHeight: input.menuBarHeight,
                            frontmostPID: input.frontmostPID,
                        )
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable [weak self] _ in
                task.cancel()
                _ = self?.state.withLock { current in current.subscribers.removeValue(forKey: token) }
            }
        }
    }

    // --- [PRIVATE_HELPERS]

    private static func rightmostAppMenuItemX(for pid: pid_t, displayBounds: CGRect, timeoutSeconds: Float) -> Double {
        let app = AXUIElementCreateApplication(pid)
        _ = app.setMessagingTimeout(timeoutSeconds)
        guard let menuBar = app.rawAttribute(.menuBar).value.flatMap(AXUIElement.decode) else {
            return displayBounds.minX
        }
        let children = (menuBar.rawAttribute(.children).value as? [AnyObject] ?? []).compactMap { candidate in
            AXUIElement.decode(candidate as CFTypeRef)
        }
        let frames: [CGRect] = children.compactMap(\.frame)
        return
            frames
            .filter { frame in displayBounds.intersects(frame) }
            .map { frame in Double(frame.maxX) }
            .max() ?? Double(displayBounds.minX)
    }

    private static func leftmostControlCenterItemX(displayBounds: CGRect) -> Double? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.compactMap { entry -> Double? in
            guard
                let layer = entry[kCGWindowLayer as String] as? Int,
                layer == 25,
                let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                displayBounds.intersects(rect),
                rect.width < displayBounds.width * 0.5
            else { return nil }
            return rect.minX
        }.min()
    }
}
