internal import AppKit
internal import AsyncAlgorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameMotion: Hashable, Sendable {
    case instant
    case eased(UnitCurve = .easeOut, over: Duration = .milliseconds(180), every: Duration = .milliseconds(16))

    @MainActor public static func system(_ motion: Self = .eased()) -> Self { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .instant : motion }

    public func steps(clock: some Clock<Duration> = ContinuousClock()) -> some AsyncSequence<Double, Never> & Sendable {
        let (curve, duration, step): (UnitCurve, Duration, Duration) =
            switch self {
            case .eased(let curve, let duration, let step) where step > .zero: (curve, duration, step)
            case .instant, .eased: (.linear, .zero, .nanoseconds(1))
            }
        let started = clock.now
        return AsyncTimerSequence(interval: step, clock: clock).map { now in started.duration(to: now) / duration }.prefix { progress in progress < 1 }.map(curve.value(at:))
    }
}
