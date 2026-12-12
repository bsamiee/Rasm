internal import AppKit
internal import Concurrency
package import CoreGraphics
internal import Synchronization
package import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

package enum FrameMotionPolicy: Hashable, Sendable {
    case instant
    case eased(UnitCurve = .easeOut, over: Duration = .milliseconds(180), every: Duration = .milliseconds(16))

    @MainActor package static func system(_ policy: Self = .eased()) -> Self { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .instant : policy }

    fileprivate func value(at fraction: Double) -> Double {
        switch self {
        case .instant: 1
        case .eased(let curve, _, _): curve.value(at: min(max(0, fraction), 1))
        }
    }

    package func progress(clock: some Clock<Duration> = ContinuousClock()) -> AsyncStream<Double> {
        let started = clock.now
        let elapsed = Mutex<Duration?>(.zero)
        return AsyncStream(unfolding: { () async -> Double? in
            switch (self, Task.isCancelled ? nil : elapsed.withLock { state in state.take() }) {
            case (_, nil): nil
            case (.eased(_, let duration, let step), let last?) where duration > .zero && step > .zero:
                (try? await clock.sleep(until: started.advanced(by: min(last + step, duration)), tolerance: nil)).map { (_: Void) -> Double in
                    let reached = started.duration(to: clock.now)
                    elapsed.withLock { state in state = reached < duration ? reached : nil }
                    return value(at: reached / duration)
                }
            case (.instant, _?), (.eased, _?): 1
            }
        })
    }
}

// --- [MODELS] --------------------------------------------------------------------------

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
        policy.progress(clock: clock).map(interpolated)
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
