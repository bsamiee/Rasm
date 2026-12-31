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

    public func attach(to view: NSView) { install { proxy, selector in view.displayLink(target: proxy, selector: selector) } }
    public func attach(to screen: NSScreen) { install { proxy, selector in screen.displayLink(target: proxy, selector: selector) } }

    public func receiveFrame(timestamp: TimeInterval, targetTimestamp: TimeInterval) { state.recordFrame(timestamp: timestamp, targetTimestamp: targetTimestamp).map { tick in onTick(tick) } }

    public func stop() {
        displayLink.take()?.invalidate()
        state.reset()
    }

    private func install(_ makeLink: (DisplayLinkTarget, Selector) -> CADisplayLink) {
        stop()
        let proxy = DisplayLinkTarget { [weak self] link in
            switch self?.displayLink {
            case link?: self?.receiveFrame(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp)
            case .some, nil: ()
            }
        }
        let link = makeLink(proxy, #selector(DisplayLinkTarget.handle(_:)))
        displayLink = link
        settle()
        link.add(to: .main, forMode: .common)
    }

    private func settle() {
        displayLink?.isPaused = state.isResting
        displayLink?.preferredFrameRateRange = state.frameRateRange ?? .default
    }
}

struct FramePacerState: Equatable, Sendable {
    var activity = RenderActivity.active { didSet { previousTarget = isResting ? nil : previousTarget } }
    var preferredFrameRateRange: CAFrameRateRange?
    var isPaused = false { didSet { previousTarget = isResting ? nil : previousTarget } }
    private var elapsed: TimeInterval = 0
    private var previousTarget: TimeInterval?

    init(activity: RenderActivity = .active, preferredFrameRateRange: CAFrameRateRange? = nil, isPaused: Bool = false) {
        (self.activity, self.preferredFrameRateRange, self.isPaused) = (activity, preferredFrameRateRange, isPaused)
    }

    var isResting: Bool { activity.isPaused || isPaused }

    var frameRateRange: CAFrameRateRange? {
        switch activity.effectiveHz {
        case nil: preferredFrameRateRange
        case 0: nil
        case let hz?: (preferredFrameRateRange ?? .default).limited(to: Float(hz))
        }
    }

    mutating func recordFrame(timestamp: TimeInterval, targetTimestamp: TimeInterval) -> FrameTick? {
        let duration = targetTimestamp - (previousTarget ?? timestamp)
        let advanced = elapsed + duration
        let isDue = !isResting && timestamp.isFinite && targetTimestamp > timestamp && advanced > elapsed && advanced.isFinite
        (elapsed, previousTarget) = isDue ? (advanced, targetTimestamp) : (elapsed, previousTarget)
        let requested = frameRateRange.flatMap { range in range.preferred?.positiveFinite ?? range.maximum.positiveFinite }
        let cadence = requested.map(Double.init) ?? 1 / (targetTimestamp - timestamp)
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
