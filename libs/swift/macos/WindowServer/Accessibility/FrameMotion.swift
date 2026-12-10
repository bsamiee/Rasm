public import AppKit
public import CoreGraphics
internal import Synchronization
public import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct MotionPolicy: Equatable, Sendable {
    // --- [PROPERTIES]

    public let duration: Duration
    public let stepInterval: Duration
    public let curve: CubicBezierCurve
    public let reducedMotion: Bool

    // --- [CONSTANTS]

    public static let `default` = Self()
    public static let instant = Self(duration: .zero, stepInterval: .zero, curve: .linear, reducedMotion: true)

    // --- [INITIALIZATION]

    public init(
        duration: Duration = .milliseconds(180),
        stepInterval: Duration = .milliseconds(16),
        curve: CubicBezierCurve = .easeOut,
        reducedMotion: Bool = false,
    ) {
        self.duration = duration
        self.stepInterval = stepInterval
        self.curve = curve
        self.reducedMotion = reducedMotion
    }

    @MainActor
    public static func system(
        duration: Duration = .milliseconds(180),
        stepInterval: Duration = .milliseconds(16),
        curve: CubicBezierCurve = .easeOut,
    ) -> Self {
        Self(
            duration: duration,
            stepInterval: stepInterval,
            curve: curve,
            reducedMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
        )
    }
}

public struct FrameTiming: Equatable, Sendable {
    // --- [PROPERTIES]

    public let progress: Double
    public let easedProgress: Double
    public let isFinal: Bool

    // --- [INITIALIZATION]

    public init(progress: Double, curve: CubicBezierCurve) {
        let clamped = min(max(0, progress), 1)
        self.progress = clamped
        easedProgress = curve.value(atProgress: clamped)
        isFinal = clamped >= 1
    }

    public static func schedule(policy: MotionPolicy) -> [(stepDelay: Duration, timing: Self)] {
        guard !policy.reducedMotion, policy.duration > .zero, policy.stepInterval > .zero else {
            return [(.zero, Self(progress: 1, curve: policy.curve))]
        }
        let totalNanos = policy.duration.nanosecondsTotal
        let stepNanos = max(1, policy.stepInterval.nanosecondsTotal)
        let stepCount = max(1, Int((totalNanos + stepNanos - 1) / stepNanos))
        return (1...stepCount).map { index in
            let progress = Double(index) / Double(stepCount)
            let delay =
                index == stepCount
                ? Duration.nanoseconds(max(0, totalNanos - stepNanos * Int64(stepCount - 1)))
                : policy.stepInterval
            return (delay, Self(progress: progress, curve: policy.curve))
        }
    }
}

public struct FrameMotion: Equatable, Sendable {
    // --- [PROPERTIES]

    public let from: CGRect
    public let to: CGRect
    public let policy: MotionPolicy

    // --- [INITIALIZATION]

    public init(from: CGRect, to: CGRect, policy: MotionPolicy = .default) {
        self.from = from
        self.to = to
        self.policy = policy
    }

    // --- [INTERPOLATION]

    public func frame(atProgress progress: Double) -> CGRect {
        guard !policy.reducedMotion, policy.duration > .zero else { return to }
        let timing = FrameTiming(progress: progress, curve: policy.curve)
        return timing.isFinal ? to : interpolate(from: from, to: to, factor: timing.easedProgress)
    }

    public func frames<ClockType: Clock>(clock: ClockType = ContinuousClock()) -> AsyncStream<CGRect> where ClockType.Duration == Duration {
        let steps = FrameTiming.schedule(policy: policy)
        let from = from
        let to = to
        return AsyncStream { continuation in
            let task = Task {
                for (delay, timing) in steps {
                    guard !Task.isCancelled else { break }
                    if delay > .zero, (try? await clock.sleep(for: delay)) == nil {
                        break
                    }
                    let frame = timing.isFinal ? to : interpolate(from: from, to: to, factor: timing.easedProgress)
                    continuation.yield(frame)
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class FrameMotionCoordinator: Sendable {
    private struct ActiveEntry: Sendable {
        let token: UInt64
        let task: Task<Void, Never>
    }

    private struct CoordinatorState: Sendable {
        var nextToken: UInt64 = 1
        var entries: [CGWindowID: ActiveEntry] = [:]
    }

    private let state = Mutex(CoordinatorState())

    public init() {}

    deinit {
        cancelAll()
    }

    @discardableResult
    public func start<ClockType: Clock>(
        windowID: CGWindowID,
        motion: FrameMotion,
        clock: ClockType = ContinuousClock(),
        applyFrame: @escaping @Sendable (CGRect) async -> Void,
    ) -> Task<Void, Never> where ClockType.Duration == Duration {
        let token = state.withLock { current in
            let assigned = current.nextToken
            current.nextToken &+= 1
            return assigned
        }
        let task = Task { [weak self] in
            for await frame in motion.frames(clock: clock) {
                guard !Task.isCancelled else { break }
                await applyFrame(frame)
            }
            self?.clearIfMatching(windowID: windowID, expectedToken: token)
        }
        let prior = state.withLock { current -> Task<Void, Never>? in
            let existing = current.entries[windowID]?.task
            current.entries[windowID] = ActiveEntry(token: token, task: task)
            return existing
        }
        prior?.cancel()
        return task
    }

    public func cancel(windowID: CGWindowID) {
        let entry = state.withLock { current in current.entries.removeValue(forKey: windowID) }
        entry?.task.cancel()
    }

    public func cancelAll() {
        let drained = state.withLock { current -> [ActiveEntry] in
            let values = Array(current.entries.values)
            current.entries.removeAll()
            return values
        }
        for entry in drained {
            entry.task.cancel()
        }
    }

    private func clearIfMatching(windowID: CGWindowID, expectedToken: UInt64) {
        state.withLock { current in
            guard current.entries[windowID]?.token == expectedToken else { return }
            _ = current.entries.removeValue(forKey: windowID)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func interpolate(from: CGRect, to: CGRect, factor: Double) -> CGRect {
    let f = min(max(0, factor), 1)
    return CGRect(
        x: from.origin.x + (to.origin.x - from.origin.x) * f,
        y: from.origin.y + (to.origin.y - from.origin.y) * f,
        width: from.width + (to.width - from.width) * f,
        height: from.height + (to.height - from.height) * f,
    )
}

extension Duration {
    fileprivate var nanosecondsTotal: Int64 {
        let components = self.components
        return components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
    }
}
