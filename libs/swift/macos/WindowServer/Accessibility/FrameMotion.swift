internal import AppKit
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
        return Array(
            sequence(state: Duration.zero) { elapsed -> (stepDelay: Duration, timing: Self)? in
                guard elapsed < policy.duration else { return nil }
                let delay = min(policy.stepInterval, policy.duration - elapsed)
                elapsed += delay
                return (delay, Self(progress: elapsed / policy.duration, curve: policy.curve))
            }
        )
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
        guard !policy.reducedMotion, policy.duration > .zero, policy.stepInterval > .zero else { return to }
        let timing = FrameTiming(progress: progress, curve: policy.curve)
        return timing.isFinal ? to : interpolate(from: from, to: to, factor: timing.easedProgress)
    }

    public func frames<ClockType: Clock>(clock: ClockType = ContinuousClock()) -> AsyncStream<CGRect> where ClockType.Duration == Duration {
        let started = clock.now
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                defer { continuation.finish() }
                guard !Task.isCancelled else { return }
                guard !policy.reducedMotion, policy.duration > .zero, policy.stepInterval > .zero else {
                    continuation.yield(to)
                    return
                }
                let deadline = started.advanced(by: policy.duration)
                var wake = min(started.advanced(by: policy.stepInterval), deadline)
                while !Task.isCancelled {
                    do {
                        try await clock.sleep(until: wake, tolerance: nil)
                    } catch { return }
                    guard !Task.isCancelled else { return }
                    let now = clock.now
                    let elapsed = started.duration(to: now)
                    continuation.yield(frame(atProgress: elapsed / policy.duration))
                    guard now < deadline else { return }
                    wake = min(now.advanced(by: policy.stepInterval), deadline)
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class FrameMotionCoordinator: Sendable {
    // --- [STATE]

    private struct ActiveEntry: Sendable {
        let token: UInt64
        let task: Task<Void, Never>
    }

    private struct CoordinatorState: Sendable {
        var nextToken: UInt64 = 1
        var entries: [CGWindowID: ActiveEntry] = [:]
    }

    private let state = Mutex(CoordinatorState())

    // --- [LIFECYCLE]

    public init() {}

    deinit {
        cancelAll()
    }

    // --- [MOTION]

    @discardableResult
    public func start<ClockType: Clock>(
        windowID: CGWindowID,
        motion: FrameMotion,
        clock: ClockType = ContinuousClock(),
        applyFrame: @escaping @Sendable (CGRect) async -> Void,
    ) -> Task<Void, Never> where ClockType.Duration == Duration {
        let (task, prior) = state.withLock { current -> (Task<Void, Never>, Task<Void, Never>?) in
            let token = current.nextToken
            current.nextToken &+= 1
            let prior = current.entries[windowID]?.task
            let task = Task { [weak self] in
                if let prior { await prior.value }
                defer { self?.clearIfMatching(windowID: windowID, expectedToken: token) }
                guard !Task.isCancelled else { return }
                for await frame in motion.frames(clock: clock) {
                    guard !Task.isCancelled else { break }
                    await applyFrame(frame)
                }
            }
            current.entries[windowID] = ActiveEntry(token: token, task: task)
            return (task, prior)
        }
        prior?.cancel()
        return task
    }

    public func cancel(windowID: CGWindowID) {
        let task = state.withLock { current in current.entries[windowID]?.task }
        task?.cancel()
    }

    public func cancelAll() {
        let tasks = state.withLock { current in current.entries.values.map(\.task) }
        for task in tasks {
            task.cancel()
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
    CGRect(
        x: from.origin.x + (to.origin.x - from.origin.x) * factor,
        y: from.origin.y + (to.origin.y - from.origin.y) * factor,
        width: from.width + (to.width - from.width) * factor,
        height: from.height + (to.height - from.height) * factor,
    )
}
