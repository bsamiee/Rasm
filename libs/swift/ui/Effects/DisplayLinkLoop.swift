@unsafe @preconcurrency internal import CoreFoundation
internal import Foundation
@unsafe @preconcurrency internal import QuartzCore
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class DisplayLinkLoop: Thread {
    struct Playback: Sendable {
        let range: CAFrameRateRange
        let latency: Float

        func apply(to link: CAMetalDisplayLink, enabled: Bool = true) {
            link.preferredFrameRateRange = range
            link.preferredFrameLatency = latency
            link.isPaused = !enabled
        }
    }

    private final class Mailbox: Sendable {
        enum Command: Sendable {
            case register(UUID, Playback, @Sendable () -> Bool)
            case update(UUID, Playback)
            case wake(UUID)
            case unregister(UUID)
        }

        private let state = Mutex<(commands: [Command], wakeup: (CFRunLoop, CFRunLoopSource)?)>(([], nil))

        func setWakeup(_ wakeup: (CFRunLoop, CFRunLoopSource)?) { state.withLock { $0.wakeup = wakeup } }

        func enqueue(_ command: Command) {
            state.withLock { current in
                current.commands.append(command)
                current.wakeup.map { loop, source in
                    CFRunLoopSourceSignal(source)
                    CFRunLoopWakeUp(loop)
                }
            }
        }

        func drain() -> [Command] {
            state.withLock { current in
                defer { current.commands = [] }
                return current.commands
            }
        }
    }

    @MainActor static let interface = DisplayLinkLoop(on: CFRunLoopGetMain())
    @MainActor static let shared = DisplayLinkLoop(stackSize: MetalSurfaceExecutionPolicy.defaultStackSize, scheduler: SharedTickScheduler())
    let scheduler: SharedTickScheduler?
    private let mailbox = Mailbox()
    private let registration = Mutex(())
    private var pending: [UUID: CAMetalDisplayLink] = [:]
    private var links: [UUID: (link: CAMetalDisplayLink, isEligible: @Sendable () -> Bool)] = [:]

    private init(on runLoop: CFRunLoop) {
        scheduler = nil
        super.init()
        _ = install(on: runLoop)
    }

    init(stackSize: Int, scheduler: SharedTickScheduler? = nil) {
        self.scheduler = scheduler
        super.init()
        name = scheduler == nil ? "Effects.MetalSurface.RenderThread" : "Effects.MetalSurface.SharedRenderLoop"
        qualityOfService = .userInteractive
        self.stackSize = stackSize
        start()
    }

    @MainActor func register(id: UUID, layer: CAMetalLayer, delegate: any CAMetalDisplayLinkDelegate & Sendable, playback: Playback, isEligible: @escaping @Sendable () -> Bool) -> @Sendable () -> Void
    {
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.delegate = delegate
        link.isPaused = true
        registration.withLock { _ in pending[id] = link }
        mailbox.enqueue(.register(id, playback, isEligible))
        return { [weak mailbox] in mailbox?.enqueue(.wake(id)) }
    }

    func update(id: UUID, playback: Playback) { mailbox.enqueue(.update(id, playback)) }

    func unregister(id: UUID) { mailbox.enqueue(.unregister(id)) }

    override func main() {
        switch install(on: CFRunLoopGetCurrent()) {
        case let source?:
            CFRunLoopRun()
            mailbox.setWakeup(nil)
            links.values.forEach { $0.link.invalidate() }
            CFRunLoopSourceInvalidate(source)
        case nil: break
        }
    }

    private func install(on runLoop: CFRunLoop) -> CFRunLoopSource? {
        var context = unsafe CFRunLoopSourceContext()
        unsafe context.info = Unmanaged.passUnretained(self).toOpaque()
        unsafe context.perform = { info in
            switch unsafe info {
            case let pointer?: unsafe Unmanaged<DisplayLinkLoop>.fromOpaque(pointer).takeUnretainedValue().drain()
            case nil: break
            }
        }
        let source = unsafe CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
        source.map { source in
            CFRunLoopAddSource(runLoop, source, CFRunLoopMode.commonModes)
            mailbox.setWakeup((runLoop, source))
            CFRunLoopSourceSignal(source)
        }
        return source
    }

    private func drain() {
        mailbox.drain().forEach { command in
            switch command {
            case .register(let id, let playback, let isEligible):
                registration.withLock { _ in
                    pending.removeValue(forKey: id).map { link in
                        links[id] = (link, isEligible)
                        link.add(to: .current, forMode: .common)
                        playback.apply(to: link, enabled: isEligible())
                    }
                }
            case .update(let id, let playback): links[id].map { playback.apply(to: $0.link, enabled: $0.isEligible()) }
            case .wake(let id): links[id].map { $0.link.isPaused = !$0.isEligible() }
            case .unregister(let id):
                links.removeValue(forKey: id)?.link.invalidate()
                switch scheduler {
                case let shared?: shared.unregister(id: id)
                case nil where Thread.current === self: CFRunLoopStop(CFRunLoopGetCurrent())
                case nil: ()
                }
            }
        }
    }
}

final class SharedTickScheduler: Sendable {
    private struct TurnState: Sendable {
        var turnTimestamp: CFTimeInterval = 0
        var ticksInTurn = 0
        var priority: Set<UUID> = []
        var nextDeferred: Set<UUID> = []
    }

    private let state = Mutex(TurnState())

    func admit(id: UUID, targetTimestamp: CFTimeInterval, maxTicksPerTurn: Int) -> Bool {
        let limit = max(1, maxTicksPerTurn)
        return state.withLock { current in
            current = abs(targetTimestamp - current.turnTimestamp) > 0.001 ? TurnState(turnTimestamp: targetTimestamp, priority: current.nextDeferred) : current
            switch current.ticksInTurn {
            case ..<limit where current.priority.isEmpty || current.priority.contains(id):
                current.priority.remove(id)
                current.nextDeferred.remove(id)
                current.ticksInTurn += 1
                return true
            default:
                current.nextDeferred.insert(id)
                return false
            }
        }
    }

    func unregister(id: UUID) {
        state.withLock { current in
            current.priority.remove(id)
            current.nextDeferred.remove(id)
        }
    }
}
