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

    @MainActor private static let shared = DedicatedRunLoopThread.Startup(
        name: "Effects.MetalSurface.SharedRenderLoop", qualityOfService: .userInteractive, stackSize: MetalSurfaceExecutionPolicy.defaultStackSize)
    private static let turns = FrameTurns()

    private let thread: DedicatedRunLoopThread.Startup?
    private let limit: Int?
    private let id: ObjectIdentifier
    private let link: OSAllocatedUnfairLock<CAMetalDisplayLink?>
    private let isWanted: @Sendable () -> Bool

    @MainActor init(to layer: CAMetalLayer, on execution: MetalSurfaceExecutionPolicy?, for delegate: any CAMetalDisplayLinkDelegate & Sendable, while isWanted: @escaping @Sendable () -> Bool) {
        switch execution {
        case nil: (thread, limit) = (nil, nil)
        case .sharedRunLoop(let most): (thread, limit) = (Self.shared, most)
        case .dedicatedThread(let stackSize):
            thread = DedicatedRunLoopThread.Startup(
                name: "Effects.MetalSurface.RenderThread", qualityOfService: .userInteractive, stackSize: max(MetalSurfaceExecutionPolicy.minimumStackSize, stackSize))
            limit = nil
        }
        let made = CAMetalDisplayLink(metalLayer: layer)
        (made.delegate, made.isPaused) = (delegate, true)
        self.isWanted = isWanted
        id = ObjectIdentifier(made)
        link = OSAllocatedUnfairLock(uncheckedState: made)
        perform { [self] in link.withLock { link in link?.add(to: .current, forMode: .common) } }
    }

    func owns(_ link: CAMetalDisplayLink) -> Bool { ObjectIdentifier(link) == id }
    func admits(_ moment: CFTimeInterval, timely: Bool) -> Bool { limit.map { most in Self.turns.admit(id, at: moment, most: most, timely: timely) } ?? true }

    func play(_ playback: Playback? = nil) {
        perform { [self] in
            let isPaused = !isWanted()
            link.withLock { link in
                switch (link, playback) {
                case (let active?, let settings?): (active.preferredFrameRateRange, active.preferredFrameLatency) = (settings.range, settings.latency)
                default: break
                }
                link?.isPaused = isPaused
            }
        }
    }

    func end() {
        perform { [self] in
            link.withLock { link in link.take()?.invalidate() }
            (limit == nil ? nil : Self.turns)?.leave(id)
        }
        (limit == nil ? thread : nil)?.stop()
    }

    private func perform(_ work: @escaping @Sendable () -> Void) {
        switch thread {
        case let thread?: thread.perform(work)
        case nil: CFRunLoopGetMain().perform(work)
        }
    }
}

final class FrameTurns: Sendable {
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
