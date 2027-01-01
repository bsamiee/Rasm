internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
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

    @MainActor private static weak var shared: DedicatedRunLoopThread.Startup?
    private static let turns = FrameTurns()

    private let limit: Int?
    private let id: ObjectIdentifier
    private let owner: OSAllocatedUnfairLock<(link: CAMetalDisplayLink?, thread: DedicatedRunLoopThread.Startup?)>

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
        (made.delegate, made.isPaused) = (delegate, true)
        id = ObjectIdentifier(made)
        owner = OSAllocatedUnfairLock(uncheckedState: (made, thread))
        perform { [owner] in owner.withLockUnchecked { $0.link }?.add(to: .current, forMode: .common) }
    }

    func owns(_ link: CAMetalDisplayLink) -> Bool { ObjectIdentifier(link) == id }
    func admits(_ moment: CFTimeInterval, timely: Bool) -> Bool { limit.map { most in Self.turns.admit(id, at: moment, most: most, timely: timely) } ?? true }

    func refresh(_ playback: @escaping @Sendable (SurfaceLink) -> Playback?) {
        perform { [self] in
            switch (owner.withLockUnchecked { $0.link }, playback(self)) {
            case (let active?, let settings?) where active.isPaused || active.preferredFrameRateRange != settings.range || active.preferredFrameLatency != settings.latency:
                (active.preferredFrameRateRange, active.preferredFrameLatency, active.isPaused) = (settings.range, settings.latency, false)
            case (let active?, nil) where !active.isPaused:
                active.isPaused = true
                Self.turns.leave(id)
            default: break
            }
        }
    }

    func end() {
        perform { [owner, id] in
            let (link, thread) = owner.withLockUnchecked { exchange(&$0, with: (nil, nil)) }
            defer { extendLifetime(thread) }
            Self.turns.leave(id)
            link?.invalidate()
        }
    }

    private func perform(_ work: @escaping @Sendable () -> Void) {
        switch owner.withLockUnchecked({ $0.thread }) {
        case let thread?: thread.perform(work)
        case nil: CFRunLoopGetMain().perform(work)
        }
    }
}

private final class FrameTurns: Sendable {
    private let turn = Mutex<(moment: CFTimeInterval, drawn: Int, first: Set<ObjectIdentifier>, later: Set<ObjectIdentifier>)>((moment: 0, drawn: 0, first: [], later: []))

    func admit(_ surface: ObjectIdentifier, at moment: CFTimeInterval, most: Int, timely: Bool = true) -> Bool {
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
