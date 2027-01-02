public import AppKit
public import Concurrency
public import Desktop
public import QuartzCore
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class DisplayLink: Sendable {
    private enum Playback: Sendable { case running, paused, invalidated }

    private final class Target: NSObject, Sendable {
        private let playback: Mutex<Playback>
        private let update: @Sendable (Duration, Duration, Duration) -> Void

        init(_ playback: Playback, update: @escaping @Sendable (Duration, Duration, Duration) -> Void) {
            self.playback = Mutex(playback)
            self.update = update
        }

        private var handler: (@Sendable (Duration, Duration, Duration) -> Void)? { playback.withLock { state in state == .running ? update : nil } }

        @objc func refresh(_ link: CADisplayLink) { handler?(.seconds(link.timestamp), .seconds(link.targetTimestamp), .seconds(link.duration)) }

        func advance(to next: Playback) { playback.withLock { state in state = state == .invalidated ? .invalidated : next } }

        func settle(_ link: CADisplayLink) {
            switch playback.withLock(\.self) {
            case .invalidated: link.invalidate()
            case let current: link.isPaused = current == .paused
            }
        }
    }

    private static let shared = DedicatedRunLoopThread.Startup(name: String(reflecting: DisplayLink.self), qualityOfService: .userInteractive)
    private let target: Target
    private let settle: @Sendable () -> Void

    @MainActor public init(
        on source: FramePacer.Target, thread: DedicatedRunLoopThread? = nil, paused: Bool = false, preferredFrameRateRange: CAFrameRateRange? = nil,
        update: @escaping @Sendable (_ timestamp: Duration, _ targetTimestamp: Duration, _ duration: Duration) -> Void
    ) {
        let target = Target(paused ? .paused : .running, update: update)
        nonisolated(unsafe) let link = source.displayLink(target: target, selector: #selector(Target.refresh(_:)))
        unsafe link.preferredFrameRateRange = preferredFrameRateRange ?? link.preferredFrameRateRange
        let perform: @Sendable (@escaping @Sendable () -> Void) -> Void = thread?.perform ?? Self.shared.perform
        perform {
            unsafe link.isPaused = paused
            unsafe link.add(to: .current, forMode: .common)
        }
        self.target = target
        settle = { perform { unsafe target.settle(link) } }
    }

    deinit { invalidate() }

    public func setPaused(_ paused: Bool) { advance(to: paused ? .paused : .running) }
    public func invalidate() { advance(to: .invalidated) }

    private func advance(to next: Playback) {
        target.advance(to: next)
        settle()
    }
}

public enum FrameMotion: Hashable, Sendable {
    case instant
    case eased(UnitCurve = .easeOut, over: Duration = .milliseconds(180), every: Duration? = nil)
    case spring(Spring, initialVelocity: Double = 0, epsilon: Double, every: Duration? = nil)

    private var timing: (duration: Duration, interval: Duration?) {
        switch self {
        case .instant: return (.zero, nil)
        case .eased(_, let duration, let interval): return (duration, interval)
        case .spring(let spring, let velocity, let threshold, let interval):
            let duration = spring.settlingDuration(target: 1.0, initialVelocity: velocity, epsilon: threshold)
            return (duration.isFinite && duration > 0 && duration < Double(Int64.max) ? .seconds(duration) : .zero, interval)
        }
    }

    @MainActor public static func system(_ motion: Self = .eased()) -> Self { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .instant : motion }

    public func progress(after elapsed: Duration) -> Double {
        switch self {
        case .eased(let curve, let duration, _) where duration > .zero && elapsed < duration: curve.value(at: max(.zero, elapsed) / duration)
        case .spring(let spring, let velocity, _, _): spring.value(target: 1.0, initialVelocity: velocity, time: max(.zero, elapsed) / .seconds(1))
        case .instant, .eased: 1
        }
    }

    public func steps(on display: Display.ID? = nil, preferredFrameRateRange: CAFrameRateRange? = nil, clock: some Clock<Duration> = ContinuousClock()) -> some AsyncSequence<Double, Never> & Sendable
    {
        switch timing {
        case (let duration, let interval?) where duration > .zero && interval > .zero:
            let started = clock.now
            return ThrowingStream<Double, Never>(unfolding: {
                let now = started.duration(to: clock.now)
                let remainder = Duration(attoseconds: now.attoseconds % interval.attoseconds)
                let next = now + min(duration - now, interval - remainder)
                do { try await clock.sleep(until: started.advanced(by: next), tolerance: nil) } catch { return nil }
                let elapsed = started.duration(to: clock.now)
                return Task.isCancelled || elapsed >= duration ? nil : progress(after: elapsed)
            })
        case (let duration, nil) where duration > .zero:
            let started = Duration.seconds(CACurrentMediaTime())
            let deadline = clock.now.advanced(by: duration)
            return ThrowingStream<Double, Never>(bufferingPolicy: .bufferingNewest(1)) { ticks in
                @Sendable func expire() async {
                    defer { ticks.finish() }
                    do { try await clock.sleep(until: deadline, tolerance: nil) } catch { return }
                }
                async let timeout: Void = expire()
                @Sendable func refresh(_: Duration, _ target: Duration, _: Duration) {
                    switch target - started {
                    case let elapsed where elapsed < duration: ticks.yield(progress(after: elapsed))
                    default: ticks.finish()
                    }
                }
                let link = await MainActor.run {
                    let screen = Task.isCancelled || clock.now >= deadline ? nil : display?.screen ?? NSScreen.main
                    return screen.map { DisplayLink(on: .screen($0), preferredFrameRateRange: preferredFrameRateRange, update: refresh) }
                }
                defer { link?.invalidate() }
                ticks.onTermination = { [weak link] _ in link?.invalidate() }
                await timeout
            }
        default: return ThrowingStream<Double, Never>(unfolding: { nil })
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FramePacer.Target {
    @MainActor func displayLink(target: Any, selector: Selector) -> CADisplayLink {
        switch self {
        case .screen(let screen): screen.displayLink(target: target, selector: selector)
        case .view(let view): view.displayLink(target: target, selector: selector)
        case .window(let window): window.displayLink(target: target, selector: selector)
        }
    }
}

extension CATransaction {
    public static func withoutActions<Value: ~Copyable, Failure: Error>(_ change: () throws(Failure) -> Value) throws(Failure) -> Value {
        begin()
        defer { commit() }
        setDisableActions(true)
        return try change()
    }
}
