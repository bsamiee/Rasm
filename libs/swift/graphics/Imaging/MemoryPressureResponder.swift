internal import Concurrency
public import Host
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public protocol MemoryPressureResponder: AnyObject, Sendable {
    associatedtype Released

    var pressure: PressureSubscription { get }

    @discardableResult func applyMemoryPressure(_ level: MemoryPressure) async -> Released
}

extension MemoryPressureResponder {
    public func observeSystemPressure() { observePressure(MemoryPressure.levels(from: .warning)) }

    @discardableResult public func observePressure<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.follow(levels) { [weak self] level in _ = await self?.applyMemoryPressure(level) }
    }
}

public final class PressureSubscription: Sendable {
    private let following = Mutex<(start: Deferred<Void, Never>, task: Task<Void, Never>)?>(nil)

    public init() {}

    deinit { stop() }

    public func stop() { following.withLock { held in held.take() }?.task.cancel() }

    fileprivate func follow<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S, receive: @escaping @Sendable (MemoryPressure) async -> Void) -> Task<Void, Never> {
        let start = Deferred<Void, Never>()
        let next = Task { [weak self] in
            defer { self?.following.withLock { held in held = held?.start === start ? nil : held } }
            switch await start.outcome() {
            case nil: return
            case .success?: await levels.prefix { _ in !Task.isCancelled && self?.following.withLock { held in held?.start === start } == true }.forEach(receive)
            }
        }
        let previous = following.withLock { held in exchange(&held, with: (start, next)) }
        start.resolve()
        previous?.task.cancel()
        return next
    }
}
