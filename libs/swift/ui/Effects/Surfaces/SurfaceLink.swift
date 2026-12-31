internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import Darwin
internal import Foundation
@unsafe @preconcurrency internal import QuartzCore
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class SurfaceLink: Sendable {
    struct Playback: Equatable, Sendable {
        let range: CAFrameRateRange
        let latency: Float
    }

    private let loop: RenderLoop
    private let id: ObjectIdentifier
    private let link: Mutex<CAMetalDisplayLink>
    private let isWanted: @Sendable () -> Bool

    @MainActor init(to layer: CAMetalLayer, on loop: RenderLoop, for delegate: any CAMetalDisplayLinkDelegate & Sendable, while isWanted: @escaping @Sendable () -> Bool) {
        nonisolated(unsafe) let made = CAMetalDisplayLink(metalLayer: layer)
        unsafe (made.delegate, made.isPaused) = (delegate, true)
        (self.loop, self.isWanted) = (loop, isWanted)
        id = unsafe ObjectIdentifier(made)
        link = unsafe Mutex(made)
        loop.perform { [self] in link.withLock { link in link.add(to: .current, forMode: .common) } }
    }

    func owns(_ link: CAMetalDisplayLink) -> Bool { ObjectIdentifier(link) == id }

    func admits(_ moment: CFTimeInterval, most: Int) -> Bool { loop.turns?.admit(id, at: moment, most: most) ?? true }

    func play(_ playback: Playback) {
        loop.perform { [self] in
            let isPaused = !isWanted()
            link.withLock { link in (link.preferredFrameRateRange, link.preferredFrameLatency, link.isPaused) = (playback.range, playback.latency, isPaused) }
        }
    }

    func wake() {
        loop.perform { [self] in
            let isPaused = !isWanted()
            link.withLock { link in link.isPaused = isPaused }
        }
    }

    func end() {
        loop.perform { [self] in
            link.withLock { link in link.invalidate() }
            loop.turns?.leave(id)
        }
    }
}

final class RenderLoop: Sendable {
    @MainActor static let interface = RenderLoop(nil)
    @MainActor static let shared = RenderLoop(
        DedicatedRunLoopThread(name: "Effects.MetalSurface.SharedRenderLoop", qualityOfService: .userInteractive, stackSize: MetalSurfaceExecutionPolicy.defaultStackSize), turns: FrameTurns())

    let turns: FrameTurns?
    private let thread: DedicatedRunLoopThread?

    private init(_ thread: DedicatedRunLoopThread?, turns: FrameTurns? = nil) { (self.thread, self.turns) = (thread, turns) }

    convenience init(stackSize: Int) {
        let page = Int(getpagesize())
        self.init(DedicatedRunLoopThread(name: "Effects.MetalSurface.RenderThread", qualityOfService: .userInteractive, stackSize: (stackSize + page - 1) / page * page))
    }

    func perform(_ work: @escaping @Sendable () -> Void) {
        switch thread {
        case let thread?: thread.perform(work)
        case nil: CFRunLoopGetMain().perform(work)
        }
    }
}

final class FrameTurns: Sendable {
    private let turn = Mutex<(moment: CFTimeInterval, drawn: Int, first: Set<ObjectIdentifier>, later: Set<ObjectIdentifier>)>((moment: 0, drawn: 0, first: [], later: []))

    func admit(_ surface: ObjectIdentifier, at moment: CFTimeInterval, most: Int) -> Bool {
        turn.withLock { turn in
            turn = abs(moment - turn.moment) > 0.001 ? (moment: moment, drawn: 0, first: turn.later, later: []) : turn
            let isAdmitted = turn.drawn < max(1, most) && (turn.first.isEmpty || turn.first.contains(surface))
            turn.drawn += isAdmitted ? 1 : 0
            turn.first.subtract(isAdmitted ? [surface] : [])
            turn.later = isAdmitted ? turn.later.subtracting([surface]) : turn.later.union([surface])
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
