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

struct FramePacerState: Equatable, Sendable {
    private(set) var activity = RenderActivity.active
    private(set) var preferredFrameRateRange: CAFrameRateRange?
    private(set) var isPaused = false
    private(set) var elapsed: TimeInterval = 0
    private var previousTarget: TimeInterval?

    var isEffectivelyPaused: Bool { activity.isPaused || isPaused }

    var frameRateRange: CAFrameRateRange? {
        switch activity.effectiveHz {
        case nil: preferredFrameRateRange
        case 0: nil
        case let hz?: CAFrameRateRange(minimum: Float(hz), maximum: Float(hz), preferred: Float(hz))
        }
    }

    mutating func updateActivity(_ activity: RenderActivity) {
        self.activity = activity
        previousTarget = isEffectivelyPaused ? nil : previousTarget
    }

    mutating func setPaused(_ paused: Bool) {
        isPaused = paused
        previousTarget = isEffectivelyPaused ? nil : previousTarget
    }

    mutating func updatePreferredFrameRateRange(_ range: CAFrameRateRange?) { preferredFrameRateRange = range }

    mutating func recordFrame(timestamp: TimeInterval, targetTimestamp: TimeInterval) -> FrameTick? {
        let previous = previousTarget ?? timestamp
        let duration = targetTimestamp - previous
        switch duration {
        case 0... where !isEffectivelyPaused && timestamp.isFinite && targetTimestamp > timestamp && duration.isFinite && duration > 0 && (elapsed + duration).isFinite:
            elapsed += duration
            previousTarget = targetTimestamp
            let requested = frameRateRange.map { Double($0.preferred ?? $0.maximum) } ?? 0
            let cadence = requested > 0 ? requested : 1 / (targetTimestamp - timestamp)
            let targetHz = Int(exactly: cadence.rounded()) ?? .max
            return FrameTick(timestamp: timestamp, targetTimestamp: targetTimestamp, duration: duration, elapsed: elapsed, targetHz: targetHz)
        default: return nil
        }
    }

    mutating func reset() {
        elapsed = 0
        previousTarget = nil
    }
}

@MainActor public final class FramePacer {
    private var state: FramePacerState
    private var displayLink: CADisplayLink?
    private let onTick: @MainActor (FrameTick) -> Void

    public init(activity: RenderActivity = .active, preferredFrameRateRange: CAFrameRateRange? = nil, isPaused: Bool = false, onTick: @escaping @MainActor (FrameTick) -> Void) {
        state = FramePacerState(activity: activity, preferredFrameRateRange: preferredFrameRateRange, isPaused: isPaused)
        self.onTick = onTick
    }

    isolated deinit { stop() }

    public var activity: RenderActivity { state.activity }

    public var isAttached: Bool { displayLink != nil }

    public var isPaused: Bool {
        get { state.isEffectivelyPaused }
        set {
            state.setPaused(newValue)
            applyActivity()
        }
    }

    public var preferredFrameRateRange: CAFrameRateRange? {
        get { state.preferredFrameRateRange }
        set {
            state.updatePreferredFrameRateRange(newValue)
            applyActivity()
        }
    }

    public func attach(to view: NSView) { install { proxy, selector in view.displayLink(target: proxy, selector: selector) } }

    public func attach(to screen: NSScreen) { install { proxy, selector in screen.displayLink(target: proxy, selector: selector) } }

    private func install(_ makeLink: (DisplayLinkTarget, Selector) -> CADisplayLink) {
        stop()
        let proxy = DisplayLinkTarget { [weak self] link in self?.receiveFrame(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp) }
        let link = makeLink(proxy, #selector(DisplayLinkTarget.handle(_:)))
        displayLink = link
        applyActivity()
        link.add(to: .main, forMode: .common)
    }

    public func updateActivity(_ activity: RenderActivity) {
        state.updateActivity(activity)
        applyActivity()
    }

    public func receiveFrame(timestamp: TimeInterval, targetTimestamp: TimeInterval) {
        switch state.recordFrame(timestamp: timestamp, targetTimestamp: targetTimestamp) {
        case let tick?: onTick(tick)
        case nil: break
        }
    }

    private func applyActivity() {
        switch displayLink {
        case let link?:
            link.isPaused = state.isEffectivelyPaused
            link.preferredFrameRateRange = state.frameRateRange ?? .default
        case nil: break
        }
    }

    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
        state.reset()
    }
}

@MemberwiseInit @MainActor private final class DisplayLinkTarget: NSObject {
    @Init(.internal) private let handler: @MainActor (CADisplayLink) -> Void

    @objc func handle(_ link: CADisplayLink) { handler(link) }
}
