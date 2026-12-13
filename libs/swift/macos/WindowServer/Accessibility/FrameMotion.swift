internal import AppKit
internal import Concurrency
package import CoreGraphics
package import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package enum FrameMotionPolicy: Hashable, Sendable {
    case instant
    case eased(UnitCurve = .easeOut, over: Duration = .milliseconds(180), every: Duration = .milliseconds(16))

    @MainActor package static func system(_ policy: Self = .eased()) -> Self { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .instant : policy }

    private var cadence: (curve: UnitCurve, duration: Duration, step: Duration)? {
        switch self {
        case .eased(let curve, let duration, let step) where duration > .zero && step > .zero: (curve, duration, step)
        case .instant, .eased: nil
        }
    }

    fileprivate func value(at fraction: Double) -> Double {
        let progress = min(max(0, fraction), 1)
        return progress < 1 ? cadence.map { $0.curve.value(at: progress) } ?? 1 : 1
    }

    package func schedule() -> some Sequence<(stepDelay: Duration, timing: FrameTiming)> {
        sequence(state: Duration?.some(.zero)) { elapsed in
            switch (elapsed, cadence) {
            case (nil, _): return nil
            case (.some, nil):
                elapsed = nil
                return (.zero, FrameTiming(elapsed: .zero, duration: .zero, easedProgress: 1))
            case (let last?, let cadence?):
                let delay = min(cadence.step, cadence.duration - last)
                let reached = last + delay
                elapsed = reached < cadence.duration ? reached : nil
                return (delay, FrameTiming(elapsed: reached, duration: cadence.duration, easedProgress: value(at: reached / cadence.duration)))
            }
        }
    }

    package func timings(clock: some Clock<Duration> = ContinuousClock()) -> AsyncStream<FrameTiming> {
        let started = clock.now
        let elapsed = Mutex<Duration?>(.zero)
        return AsyncStream(unfolding: { () async -> FrameTiming? in
            switch (cadence, Task.isCancelled ? nil : elapsed.withLock { state in state.take() }) {
            case (_, nil): nil
            case (let cadence?, let last?):
                switch await Result(catching: { () async throws(CancellationError) in try await clock.sleep(until: started.advanced(by: min(last + cadence.step, cadence.duration)), tolerance: nil) })
                {
                case .success:
                    {
                        let reached = min(started.duration(to: clock.now), cadence.duration)
                        let timing = FrameTiming(elapsed: reached, duration: cadence.duration, easedProgress: value(at: reached / cadence.duration))
                        elapsed.withLock { state in state = timing.isFinal ? nil : reached }
                        return Task.isCancelled ? nil : timing
                    }()
                case .failure: nil
                }
            case (nil, _?): FrameTiming(elapsed: .zero, duration: .zero, easedProgress: 1)
            }
        })
    }
}

// --- [MODELS] --------------------------------------------------------------------------

package struct FrameTiming: Equatable, Sendable {
    package let elapsed: Duration
    package let easedProgress: Double
    private let duration: Duration

    package var isFinal: Bool { elapsed >= duration }
    package var progress: Double { isFinal ? 1 : elapsed / duration }

    fileprivate init(elapsed: Duration, duration: Duration, easedProgress: Double) { (self.elapsed, self.duration, self.easedProgress) = (elapsed, duration, easedProgress) }
}

package struct FrameMotion: Equatable, Sendable {
    // --- [PROPERTIES]

    package let from: CGRect
    package let to: CGRect
    package let policy: FrameMotionPolicy

    package init(from: CGRect, to: CGRect, policy: FrameMotionPolicy = .eased()) { (self.from, self.to, self.policy) = (from, to, policy) }

    // --- [INTERPOLATION]

    package func frame(atProgress progress: Double) -> CGRect { interpolated(at: policy.value(at: progress)) }

    package func interpolated(at fraction: Double) -> CGRect {
        let mix = { (side: KeyPath<CGRect, CGFloat>) -> CGFloat in from[keyPath: side] * (1 - fraction) + to[keyPath: side] * fraction }
        return CGRect(x: mix(\.origin.x), y: mix(\.origin.y), width: mix(\.size.width), height: mix(\.size.height))
    }

    package func frames(clock: some Clock<Duration> = ContinuousClock()) -> some AsyncSequence<CGRect, Never> & Sendable {
        policy.timings(clock: clock).map { timing in timing.isFinal ? to : interpolated(at: timing.easedProgress) }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class FrameMotionCoordinator: Sendable {
    // --- [STATE]

    private let running = Mutex<[CGWindowID: (token: UInt64, task: Task<Void, Never>)]>([:])

    // --- [LIFECYCLE]

    package init() {}

    deinit { cancelAll() }

    // --- [MOTION]

    @discardableResult package func start(
        windowID: CGWindowID, motion: FrameMotion, clock: some Clock<Duration> = ContinuousClock(), applyFrame: @escaping @Sendable (CGRect) async -> Void
    ) -> Task<Void, Never> {
        let (task, prior) = running.withLock { table -> (Task<Void, Never>, Task<Void, Never>?) in
            let prior = table[windowID]
            let token = (prior?.token ?? 0) &+ 1
            let task = Task { [weak self] in
                await prior?.task.value
                await motion.frames(clock: clock).forEach { frame in await applyFrame(frame) }
                self?.running.withLock { table in table[windowID] = table[windowID].flatMap { entry in entry.token == token ? nil : entry } }
            }
            table[windowID] = (token, task)
            return (task, prior?.task)
        }
        prior?.cancel()
        return task
    }

    package func cancel(windowID: CGWindowID) { running.withLock { table in table[windowID]?.task }?.cancel() }

    package func cancelAll() { running.withLock { table in table.values.map(\.task) }.forEach { task in task.cancel() } }
}
