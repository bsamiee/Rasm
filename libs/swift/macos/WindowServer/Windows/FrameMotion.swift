internal import AppKit
internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameMotion: Hashable, Sendable {
    case instant
    case eased(UnitCurve = .easeOut, over: Duration = .milliseconds(180), every: Duration? = nil)

    @MainActor public static func system(_ motion: Self = .eased()) -> Self { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .instant : motion }

    public func progress(after elapsed: Duration) -> Double {
        switch self {
        case .eased(let curve, let duration, _) where elapsed < duration: curve.value(at: max(.zero, elapsed) / duration)
        case .instant, .eased: 1
        }
    }

    public func steps(clock: some Clock<Duration> = ContinuousClock()) -> any AsyncSequence<Double, Never> & Sendable {
        switch self {
        case .eased(let curve, let duration, let interval?) where duration > .zero && interval > .zero:
            let started = clock.now
            return AsyncStream(unfolding: {
                let next = min(duration, interval * ((started.duration(to: clock.now) / interval).rounded(.down) + 1))
                let isAwake = (try? await clock.sleep(until: started.advanced(by: next), tolerance: nil)) != nil
                let progress = started.duration(to: clock.now) / duration
                return isAwake && progress < 1 ? curve.value(at: progress) : nil
            })
        case .eased(let curve, let duration, nil) where duration > .zero:
            return DisplayRefreshes.elapsed(until: clock.now.advanced(by: duration), clock: clock).map { elapsed in elapsed / duration }.prefix { progress in progress < 1 }.map(curve.value(at:))
        case .instant, .eased: return AsyncStream<Double> { continuation in continuation.finish() }
        }
    }
}

@MainActor private final class DisplayRefreshes: NSObject {
    private let ticks: AsyncStream<Duration>.Continuation
    private var link: CADisplayLink?
    private var started: CFTimeInterval?

    private init(on screen: NSScreen, yieldingTo ticks: AsyncStream<Duration>.Continuation) {
        self.ticks = ticks
        super.init()
        link = screen.displayLink(target: self, selector: #selector(refresh(_:)))
        link?.add(to: .main, forMode: .common)
    }

    nonisolated static func elapsed<Timing: Clock<Duration>>(until deadline: Timing.Instant, clock: Timing) -> AsyncStream<Duration> {
        let (elapsed, ticks) = AsyncStream<Duration>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let refreshing = Task { @MainActor in
            defer { ticks.finish() }
            let screen = NSScreen.screens.max { slow, fast in slow.maximumFramesPerSecond < fast.maximumFramesPerSecond }
            try await screen.map { DisplayRefreshes(on: $0, yieldingTo: ticks) }?.run(until: deadline, clock: clock)
        }
        ticks.onTermination = { _ in refreshing.cancel() }
        return elapsed
    }

    private func run<Timing: Clock<Duration>>(until deadline: Timing.Instant, clock: Timing) async throws(any Error) {
        defer { link?.invalidate() }
        try await clock.sleep(until: deadline, tolerance: nil)
    }

    @objc private func refresh(_ link: CADisplayLink) {
        let first = started ?? link.timestamp
        started = first
        ticks.yield(.seconds(link.targetTimestamp - first))
    }
}
