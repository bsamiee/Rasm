internal import AppKit
package import CoreGraphics
internal import Synchronization
package import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

package enum MotionPolicy: Hashable, Sendable {
    case instant
    case eased(UnitCurve = .easeOut, over: Duration = .milliseconds(180), every: Duration = .milliseconds(16))

    @MainActor package static func system(_ policy: Self = .eased()) -> Self { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .instant : policy }
}

// --- [MODELS] --------------------------------------------------------------------------

package struct FrameMotion: Equatable, Sendable {
    // --- [PROPERTIES]

    package let from: CGRect
    package let to: CGRect
    package let policy: MotionPolicy

    package init(from: CGRect, to: CGRect, policy: MotionPolicy = .eased()) { (self.from, self.to, self.policy) = (from, to, policy) }

    // --- [INTERPOLATION]

    package func frame(atProgress progress: Double) -> CGRect {
        let eased: CGFloat =
            switch policy {
            case .instant: 1
            case .eased(let curve, _, _): curve.value(at: min(max(0, progress), 1))
            }
        let mix = { (side: KeyPath<CGRect, CGFloat>) -> CGFloat in from[keyPath: side] * (1 - eased) + to[keyPath: side] * eased }
        return CGRect(x: mix(\.origin.x), y: mix(\.origin.y), width: mix(\.size.width), height: mix(\.size.height))
    }

    package func frames(clock: some Clock<Duration> = ContinuousClock()) -> AsyncStream<CGRect> {
        let started = clock.now
        let elapsed = Mutex<Duration?>(.zero)
        return AsyncStream(unfolding: { () async -> CGRect? in
            switch (policy, elapsed.withLock { state in state.take() }) {
            case (_, nil): nil
            case (.eased(_, let duration, let step), let last?) where duration > .zero && step > .zero:
                (try? await clock.sleep(until: started.advanced(by: min(last + step, duration)), tolerance: nil)).map { (_: Void) -> CGRect in
                    let reached = started.duration(to: clock.now)
                    elapsed.withLock { state in state = reached < duration ? reached : nil }
                    return frame(atProgress: reached / duration)
                }
            case (.instant, _?), (.eased, _?): to
            }
        })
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
                await motion.frames(clock: clock).reduce(into: ()) { _, frame in await applyFrame(frame) }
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
