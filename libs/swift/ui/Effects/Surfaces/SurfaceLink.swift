@unsafe @preconcurrency internal import CoreFoundation
internal import Foundation
@unsafe @preconcurrency internal import QuartzCore
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class SurfaceLink: Sendable {
    struct Playback: Equatable, Sendable {
        let range: CAFrameRateRange
        let latency: Float
    }

    let loop: RenderLoop
    private let link: Mutex<CAMetalDisplayLink>
    private let isWanted: @Sendable () -> Bool

    @MainActor init(to layer: CAMetalLayer, on loop: RenderLoop, for delegate: any CAMetalDisplayLinkDelegate & Sendable, while isWanted: @escaping @Sendable () -> Bool) {
        let made = CAMetalDisplayLink(metalLayer: layer)
        (made.delegate, made.isPaused) = (delegate, true)
        (self.loop, self.isWanted) = (loop, isWanted)
        link = Mutex(made)
        loop.perform { [self] in link.withLock { link in link.add(to: .current, forMode: .common) } }
    }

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
        loop.perform { [self] in link.withLock { link in link.invalidate() } }
        loop.end()
    }
}

final class RenderLoop: Sendable {
    private enum Thread: Sendable { case main, shared, owned }

    @MainActor static let interface = RenderLoop(.main, CFRunLoopGetMain())
    @MainActor static let shared = RenderLoop(.shared, stackSize: MetalSurfaceExecutionPolicy.defaultStackSize)

    let turns: FrameTurns?
    private let thread: Thread
    private let state: Mutex<(loop: CFRunLoop?, waiting: [@Sendable () -> Void])>

    private init(_ thread: Thread, _ loop: CFRunLoop? = nil) {
        (self.thread, turns) = (thread, thread == .shared ? FrameTurns() : nil)
        state = Mutex((loop: loop, waiting: []))
    }

    private convenience init(_ thread: Thread, stackSize: Int) {
        self.init(thread)
        let worker = Foundation::Thread { [self] in run() }
        worker.name = thread == .shared ? "Effects.MetalSurface.SharedRenderLoop" : "Effects.MetalSurface.RenderThread"
        (worker.qualityOfService, worker.stackSize) = (.userInteractive, stackSize)
        worker.start()
    }

    convenience init(stackSize: Int) { self.init(.owned, stackSize: stackSize) }

    private func run() {
        RunLoop.current.add(Port(), forMode: .common)
        let waiting = state.withLock { state in
            state.loop = CFRunLoopGetCurrent()
            return exchange(&state.waiting, with: [])
        }
        waiting.forEach { work in work() }
        CFRunLoopRun()
    }

    func perform(_ work: @escaping @Sendable () -> Void) {
        state.withLock { state in
            switch state.loop {
            case let loop?:
                CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, work)
                CFRunLoopWakeUp(loop)
            case nil: state.waiting.append(work)
            }
        }
    }

    fileprivate func end() {
        switch thread {
        case .main, .shared: ()
        case .owned: perform { CFRunLoopStop(CFRunLoopGetCurrent()) }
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
            turn.first = isAdmitted ? turn.first.subtracting([surface]) : turn.first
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
