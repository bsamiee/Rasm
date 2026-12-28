internal import AppKit
internal import AsyncAlgorithms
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
            return AsyncTimerSequence(interval: interval, clock: clock).map { now in started.duration(to: now) / duration }.prefix { progress in progress < 1 }.map(curve.value(at:))
        case .eased(let curve, let duration, nil) where duration > .zero:
            return DisplayRefreshes.elapsed(within: duration, clock: clock).map { elapsed in elapsed / duration }.prefix { progress in progress < 1 }.map(curve.value(at:))
        case .instant, .eased: return AsyncStream<Double> { continuation in continuation.finish() }
        }
    }
}

@MainActor private final class DisplayRefreshes: NSObject {
    private let ticks: AsyncStream<Duration>.Continuation
    private var link: CADisplayLink?
    private var started: CFTimeInterval?

    private init(yieldingTo ticks: AsyncStream<Duration>.Continuation) {
        self.ticks = ticks
        super.init()
        link = NSScreen.screens.max { slow, fast in slow.maximumFramesPerSecond < fast.maximumFramesPerSecond }?.displayLink(target: self, selector: #selector(refresh(_:)))
        link?.add(to: .main, forMode: .common)
    }

    nonisolated static func elapsed(within duration: Duration, clock: some Clock<Duration>) -> AsyncStream<Duration> {
        let (elapsed, ticks) = AsyncStream<Duration>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let refreshing = Task { @MainActor in
            let refreshes = DisplayRefreshes(yieldingTo: ticks)
            do { try await clock.sleep(for: duration) } catch {}
            refreshes.link?.invalidate()
            ticks.finish()
        }
        ticks.onTermination = { _ in refreshing.cancel() }
        return elapsed
    }

    @objc private func refresh(_ link: CADisplayLink) {
        let first = started ?? link.timestamp
        started = first
        ticks.yield(.seconds(link.targetTimestamp - first))
    }
}
