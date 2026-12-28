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
        nonisolated(unsafe) let made = CAMetalDisplayLink(metalLayer: layer)
        unsafe (made.delegate, made.isPaused) = (delegate, true)
        (self.loop, self.isWanted) = (loop, isWanted)
        link = unsafe Mutex(made)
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
    private enum Kind: Sendable { case main, shared, owned }

    @MainActor static let interface = RenderLoop(.main, CFRunLoopGetMain())
    @MainActor static let shared = RenderLoop(.shared, stackSize: MetalSurfaceExecutionPolicy.defaultStackSize)

    let turns: FrameTurns?
    private let kind: Kind
    private let state: Mutex<(loop: CFRunLoop?, waiting: [@Sendable () -> Void])>

    private init(_ kind: Kind, _ loop: sending CFRunLoop? = nil) {
        (self.kind, turns) = (kind, kind == .shared ? FrameTurns() : nil)
        state = Mutex((loop: loop, waiting: []))
    }

    private convenience init(_ kind: Kind, stackSize: Int) {
        self.init(kind)
        let worker = Thread { [self] in run() }
        worker.name = kind == .shared ? "Effects.MetalSurface.SharedRenderLoop" : "Effects.MetalSurface.RenderThread"
        (worker.qualityOfService, worker.stackSize) = (.userInteractive, stackSize)
        worker.start()
    }

    convenience init(stackSize: Int) { self.init(.owned, stackSize: stackSize) }

    private func run() {
        RunLoop.current.add(Port(), forMode: .common)
        state.withLock { state in
            state.loop = CFRunLoopGetCurrent()
            state.waiting.forEach { work in Self.schedule(work, on: CFRunLoopGetCurrent()) }
            state.waiting = []
        }
        CFRunLoopRun()
    }

    func perform(_ work: @escaping @Sendable () -> Void) {
        state.withLock { state in
            switch state.loop {
            case let loop?: Self.schedule(work, on: loop)
            case nil: state.waiting.append(work)
            }
        }
    }

    private static func schedule(_ work: @escaping @Sendable () -> Void, on loop: CFRunLoop) {
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(loop)
    }

    fileprivate func end() {
        switch kind {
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
