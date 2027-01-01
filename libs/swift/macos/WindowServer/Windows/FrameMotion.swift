public import AppKit
public import Concurrency
internal import QuartzCore
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class DisplayLink: Sendable {
    private enum Playback: UInt8, AtomicRepresentable, Sendable { case running, paused, invalidated }

    private final class Target: NSObject, Sendable {
        private let tick: @Sendable (Duration, Duration) -> Void

        init(_ tick: @escaping @Sendable (Duration, Duration) -> Void) { self.tick = tick }

        @objc func refresh(_ link: CADisplayLink) { tick(.seconds(link.timestamp), .seconds(link.targetTimestamp)) }
    }

    private static let shared = DedicatedRunLoopThread.Startup(name: String(reflecting: DisplayLink.self), qualityOfService: .userInteractive)
    private let transition: @Sendable (Playback) -> Void

    @MainActor public init(on screen: NSScreen, thread: DedicatedRunLoopThread? = nil, paused: Bool = false, update: @escaping @Sendable (_ timestamp: Duration, _ targetTimestamp: Duration) -> Void) {
        let playback = Atomic<Playback>(paused ? .paused : .running)
        let target = Target { timestamp, target in
            switch playback.load(ordering: .acquiring) {
            case .running: update(timestamp, target)
            case .paused, .invalidated: break
            }
        }
        nonisolated(unsafe) let link = screen.displayLink(target: target, selector: #selector(Target.refresh(_:)))
        let perform: @Sendable (@escaping @Sendable () -> Void) -> Void = thread?.perform ?? Self.shared.perform
        perform {
            unsafe link.isPaused = paused
            unsafe link.add(to: .current, forMode: .common)
        }

        transition = { next in
            let previous =
                switch next {
                case .invalidated: playback.exchange(.invalidated, ordering: .acquiringAndReleasing)
                case .running, .paused: playback.compareExchange(expected: next == .paused ? .running : .paused, desired: next, ordering: .acquiringAndReleasing).original
                }
            switch previous {
            case .invalidated, next: break
            case _ where next == .invalidated: perform { unsafe link.invalidate() }
            default:
                perform {
                    switch playback.load(ordering: .acquiring) {
                    case .invalidated: break
                    case let current: unsafe link.isPaused = current == .paused
                    }
                }
            }
        }
    }

    deinit { invalidate() }

    public func setPaused(_ paused: Bool) { transition(paused ? .paused : .running) }

    public func invalidate() { transition(.invalidated) }
}

public enum FrameMotion: Hashable, Sendable {
    case instant
    case eased(UnitCurve = .easeOut, over: Duration = .milliseconds(180), every: Duration? = nil)

    @MainActor public static func system(_ motion: Self = .eased()) -> Self { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .instant : motion }

    public func progress(after elapsed: Duration) -> Double {
        switch self {
        case .eased(let curve, let duration, _) where duration > .zero && elapsed < duration: curve.value(at: max(.zero, elapsed) / duration)
        case .instant, .eased: 1
        }
    }

    public func steps(clock: some Clock<Duration> = ContinuousClock()) -> any AsyncSequence<Double, Never> & Sendable {
        switch self {
        case .eased(_, let duration, let interval?) where duration > .zero && interval > .zero:
            let started = clock.now
            return AsyncStream(unfolding: {
                let now = started.duration(to: clock.now)
                let remainder = Duration(attoseconds: now.attoseconds % interval.attoseconds)
                let next = now + min(duration - now, interval - remainder)
                do { try await clock.sleep(until: started.advanced(by: next), tolerance: nil) } catch { return nil }
                let elapsed = started.duration(to: clock.now)
                return Task.isCancelled || elapsed >= duration ? nil : progress(after: elapsed)
            })
        case .eased(_, let duration, nil) where duration > .zero:
            let started = Duration.seconds(CACurrentMediaTime())
            let deadline = clock.now.advanced(by: duration)
            return ThrowingStream<Double, Never>(bufferingPolicy: .bufferingNewest(1)) { ticks in
                @Sendable func expire() async {
                    defer { ticks.finish() }
                    do { try await clock.sleep(until: deadline, tolerance: nil) } catch { return }
                }
                async let timeout: Void = expire()
                @Sendable func refresh(_: Duration, _ target: Duration) {
                    switch target - started {
                    case let elapsed where elapsed < duration: ticks.yield(progress(after: elapsed))
                    default: ticks.finish()
                    }
                }
                let link = await MainActor.run {
                    let screen = Task.isCancelled || clock.now >= deadline ? nil : NSScreen.screens.max { lhs, rhs in lhs.maximumFramesPerSecond < rhs.maximumFramesPerSecond }
                    return screen.map { DisplayLink(on: $0, update: refresh) }
                }
                defer { link?.invalidate() }
                ticks.onTermination = { [weak link] _ in link?.invalidate() }
                await timeout
            }
        case .instant, .eased: return AsyncStream<Double> { continuation in continuation.finish() }
        }
    }
}
