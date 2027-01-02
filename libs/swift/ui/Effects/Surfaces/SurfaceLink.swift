internal import Concurrency
internal import Foundation
@unsafe @preconcurrency internal import QuartzCore
internal import Synchronization

private import struct os.OSAllocatedUnfairLock

// --- [TYPES] ---------------------------------------------------------------------------

final class SurfaceLink: Sendable {
    struct Playback: Equatable, Sendable {
        let range: CAFrameRateRange
        let latency: Float
    }

    private struct State {
        var link: CAMetalDisplayLink?
        var thread: DedicatedRunLoopThread.Startup?
    }

    @MainActor private static weak var shared: DedicatedRunLoopThread.Startup?
    private static let turns = FrameTurns()

    private let limit: Int?
    private let id: ObjectIdentifier
    private let owner: OSAllocatedUnfairLock<State>

    @MainActor init(to layer: CAMetalLayer, on execution: MetalSurfaceExecutionPolicy?, for delegate: any CAMetalDisplayLinkDelegate & Sendable) {
        let thread: DedicatedRunLoopThread.Startup?
        switch execution {
        case nil: (thread, limit) = (nil, nil)
        case .sharedRunLoop(let most):
            let loop =
                Self.shared
                ?? DedicatedRunLoopThread.Startup(name: "Effects.MetalSurface.SharedRenderLoop", qualityOfService: .userInteractive, stackSize: MetalSurfaceExecutionPolicy.defaultStackSize)
            (Self.shared, thread, limit) = (loop, loop, most)
        case .dedicatedThread(let stackSize):
            thread = DedicatedRunLoopThread.Startup(
                name: "Effects.MetalSurface.RenderThread", qualityOfService: .userInteractive, stackSize: max(MetalSurfaceExecutionPolicy.minimumStackSize, stackSize))
            limit = nil
        }
        let made = CAMetalDisplayLink(metalLayer: layer)
        made.isPaused = true
        id = ObjectIdentifier(made)
        owner = OSAllocatedUnfairLock(uncheckedState: State(link: made, thread: thread))
        perform { [self] in
            owner.withLockUnchecked { state in
                state.link?.delegate = delegate
                state.link?.add(to: .current, forMode: .common)
            }
        }
    }

    func owns(_ link: CAMetalDisplayLink) -> Bool { ObjectIdentifier(link) == id }
    func admits(_ moment: TimeInterval, timely: Bool) -> Bool { limit.map { most in Self.turns.admit(id, at: moment, most: most, timely: timely) } ?? true }

    func refresh(_ playback: @escaping @Sendable (SurfaceLink) -> Playback?) {
        perform { [self] in
            let settings = playback(self)
            owner.withLockUnchecked { Self.refresh($0.link, with: settings) }
        }
    }

    static func refresh(_ active: CAMetalDisplayLink?, with settings: Playback?) {
        switch (active, settings) {
        case (let active?, let settings?) where active.isPaused || active.preferredFrameRateRange != settings.range || active.preferredFrameLatency != settings.latency:
            (active.preferredFrameRateRange, active.preferredFrameLatency, active.isPaused) = (settings.range, settings.latency, false)
        case (let active?, nil) where !active.isPaused:
            active.isPaused = true
            turns.leave(ObjectIdentifier(active))
        default: break
        }
    }

    func end() {
        perform { [self] in
            let thread = owner.withLockUnchecked { state in
                state.link.take()?.invalidate()
                return state.thread.take()
            }
            defer { extendLifetime(thread) }
            Self.turns.leave(id)
        }
    }

    private func perform(_ work: @escaping @Sendable () -> Void) {
        switch owner.withLockUnchecked({ $0.thread }) {
        case let thread?: thread.perform(work)
        case nil: RunLoop.main.perform(work)
        }
    }
}

private final class FrameTurns: Sendable {
    private let turn = Mutex<(moment: TimeInterval, drawn: Int, first: Set<ObjectIdentifier>, later: Set<ObjectIdentifier>)>((moment: 0, drawn: 0, first: [], later: []))

    func admit(_ surface: ObjectIdentifier, at moment: TimeInterval, most: Int, timely: Bool = true) -> Bool {
        turn.withLock { turn in
            turn = abs(moment - turn.moment) > 0.001 ? (moment: moment, drawn: 0, first: turn.later, later: []) : turn
            let isAdmitted = turn.drawn < max(1, most) && (turn.first.isEmpty || turn.first.contains(surface))
            turn.drawn += isAdmitted && timely ? 1 : 0
            turn.first.remove(surface)
            _ = isAdmitted ? turn.later.remove(surface) : turn.later.update(with: surface)
            return isAdmitted
        }
    }

    func leave(_ surface: ObjectIdentifier) {
        turn.withLock { turn in
            turn.first.remove(surface)
            turn.later.remove(surface)
        }
    }
}
