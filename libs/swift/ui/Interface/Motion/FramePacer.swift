public import AppKit
public import Foundation
internal import MemberwiseInit
public import QuartzCore

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FrameTick: Equatable, Sendable {
    public let timestamp: TimeInterval
    public let targetTimestamp: TimeInterval
    public let duration: TimeInterval
    public let elapsed: TimeInterval
    public let targetHz: Int
}

@MainActor public final class FramePacer {
    public enum Target: ~Sendable {
        case view(NSView)
        case window(NSWindow)
        case screen(NSScreen)

        @MainActor public static func best(for window: NSWindow?, at pointer: CGPoint = NSEvent.mouseLocation) -> Self? {
            window.map(Self.window) ?? (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main).map(Self.screen)
        }
    }

    private var state: FramePacerState
    private var displayLink: CADisplayLink?
    private let onTick: @MainActor (FrameTick) -> Void

    public init(activity: RenderActivity = .active, preferredFrameRateRange: CAFrameRateRange? = nil, isPaused: Bool = false, onTick: @escaping @MainActor (FrameTick) -> Void) {
        state = FramePacerState(activity: activity, preferredFrameRateRange: preferredFrameRateRange, isPaused: isPaused)
        self.onTick = onTick
    }

    isolated deinit { displayLink?.invalidate() }

    public var isAttached: Bool { displayLink != nil }

    public var activity: RenderActivity {
        get { state.activity }
        set {
            state.activity = newValue
            settle()
        }
    }

    public var isPaused: Bool {
        get { state.isPaused }
        set {
            state.isPaused = newValue
            settle()
        }
    }

    public var preferredFrameRateRange: CAFrameRateRange? {
        get { state.preferredFrameRateRange }
        set {
            state.preferredFrameRateRange = newValue
            settle()
        }
    }

    public func receiveFrame(timestamp: TimeInterval, targetTimestamp: TimeInterval) {
        switch state.recordFrame(timestamp: timestamp, targetTimestamp: targetTimestamp) {
        case let tick?: onTick(tick)
        case nil: return
        }
    }

    public func stop() {
        displayLink.take()?.invalidate()
        state.reset()
    }

    public func attach(to target: Target, mode: RunLoop.Mode = .common) {
        stop()
        let proxy = DisplayLinkTarget { [weak self] link in
            let owner = self?.displayLink === link ? self : nil
            owner?.receiveFrame(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp)
        }
        let link = target.displayLink(target: proxy, selector: #selector(DisplayLinkTarget.handle(_:)))
        displayLink = link
        settle()
        link.add(to: .main, forMode: mode)
    }

    private func settle() {
        displayLink?.isPaused = state.isResting
        displayLink?.preferredFrameRateRange = state.frameRateRange ?? .default
    }
}

@MemberwiseInit struct FramePacerState: Equatable, Sendable {
    var activity: RenderActivity = .active { didSet { previousTarget = isResting ? nil : previousTarget } }
    var preferredFrameRateRange: CAFrameRateRange? = nil
    var isPaused: Bool = false { didSet { previousTarget = isResting ? nil : previousTarget } }
    @Init(.ignore) private var elapsed: TimeInterval = 0
    @Init(.ignore) private var previousTarget: TimeInterval?

    var isResting: Bool { activity.isPaused || isPaused }

    var frameRateRange: CAFrameRateRange? {
        switch activity {
        case .active: preferredFrameRateRange
        case .paused: nil
        case .throttled(let hz): (preferredFrameRateRange ?? .default).limited(to: Float(max(1, hz)))
        }
    }

    mutating func recordFrame(timestamp: TimeInterval, targetTimestamp: TimeInterval) -> FrameTick? {
        let interval = targetTimestamp - timestamp
        let duration = targetTimestamp - (previousTarget ?? timestamp)
        let advanced = elapsed + duration
        let isDue = !isResting && interval.positiveFinite != nil && advanced > elapsed && advanced.isFinite
        (elapsed, previousTarget) = isDue ? (advanced, targetTimestamp) : (elapsed, previousTarget)
        let requested = frameRateRange.flatMap { range in range.preferred?.positiveFinite ?? range.maximum.positiveFinite }
        let cadence = requested.map(Double.init) ?? 1 / interval
        return isDue ? FrameTick(timestamp: timestamp, targetTimestamp: targetTimestamp, duration: duration, elapsed: elapsed, targetHz: max(1, Int(exactly: cadence.rounded()) ?? .max)) : nil
    }

    mutating func reset() { (elapsed, previousTarget) = (0, nil) }
}

@MemberwiseInit @MainActor private final class DisplayLinkTarget: NSObject {
    @Init(.internal) private let handler: @MainActor (CADisplayLink) -> Void

    @objc func handle(_ link: CADisplayLink) { handler(link) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CAFrameRateRange {
    package func limited(to ceiling: Float) -> Self {
        let upper = min(maximum.positiveFinite ?? ceiling, ceiling)
        let lower = min(minimum, upper)
        return Self(minimum: lower, maximum: upper, preferred: preferred.map { min(max($0, lower), upper) } ?? upper)
    }
}
