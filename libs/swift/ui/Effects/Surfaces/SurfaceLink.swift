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

    private let loop: RenderLoop
    private let id: ObjectIdentifier
    private let link: OSAllocatedUnfairLock<CAMetalDisplayLink?>
    private let isWanted: @Sendable () -> Bool

    @MainActor init(to layer: CAMetalLayer, on loop: RenderLoop, for delegate: any CAMetalDisplayLinkDelegate & Sendable, while isWanted: @escaping @Sendable () -> Bool) {
        let made = CAMetalDisplayLink(metalLayer: layer)
        (made.delegate, made.isPaused) = (delegate, true)
        (self.loop, self.isWanted) = (loop, isWanted)
        id = ObjectIdentifier(made)
        link = OSAllocatedUnfairLock(uncheckedState: made)
        loop.perform { [self] in link.withLock { link in link?.add(to: .current, forMode: .common) } }
    }

    func owns(_ link: CAMetalDisplayLink) -> Bool { ObjectIdentifier(link) == id }
    func admits(_ moment: CFTimeInterval, most: Int, timely: Bool) -> Bool { loop.turns?.admit(id, at: moment, most: most, timely: timely) ?? true }

    func play(_ playback: Playback? = nil) {
        loop.perform { [self] in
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
        loop.perform(ending: true) { [self] in
            link.withLock { link in link.take()?.invalidate() }
            loop.turns?.leave(id)
        }
    }
}

final class RenderLoop: Sendable {
    @MainActor static let interface = RenderLoop(nil)

    @MainActor static let shared = RenderLoop(
        DedicatedRunLoopThread.Startup(name: "Effects.MetalSurface.SharedRenderLoop", qualityOfService: .userInteractive, stackSize: MetalSurfaceExecutionPolicy.defaultStackSize), turns: FrameTurns())

    let turns: FrameTurns?
    private let thread: DedicatedRunLoopThread.Startup?

    private init(_ thread: DedicatedRunLoopThread.Startup?, turns: FrameTurns? = nil) { (self.thread, self.turns) = (thread, turns) }

    convenience init(stackSize: Int) { self.init(DedicatedRunLoopThread.Startup(name: "Effects.MetalSurface.RenderThread", qualityOfService: .userInteractive, stackSize: stackSize)) }

    func perform(ending: Bool = false, _ work: @escaping @Sendable () -> Void) {
        switch thread {
        case let thread?:
            thread.perform(work)
            (ending && turns == nil ? thread : nil)?.stop()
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
