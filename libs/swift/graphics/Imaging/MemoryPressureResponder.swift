internal import Concurrency
internal import Foundation
public import Host
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public protocol MemoryPressureResponder: AnyObject, Sendable {
    associatedtype Released

    var pressure: PressureSubscription { get }

    @discardableResult func applyMemoryPressure(_ level: MemoryPressure) async -> Released
}

extension MemoryPressureResponder {
    public func observeSystemPressure() { observePressure(MemoryPressure.levels().filter { level in level > .normal }) }

    @discardableResult public func observePressure<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.follow { [weak self, weak pressure] id in
            Task {
                await levels.prefix { _ in pressure?.admits(id) == true }.forEach { level in _ = await self?.applyMemoryPressure(level) }
                pressure?.finish(id)
            }
        }
    }
}

public final class PressureSubscription: Sendable {
    private let following = Mutex<(id: UUID, task: Task<Void, Never>)?>(nil)

    public init() {}

    deinit { stop() }

    public func stop() { following.withLock { held in held.take() }?.task.cancel() }

    fileprivate func follow(_ start: (UUID) -> Task<Void, Never>) -> Task<Void, Never> {
        let id = UUID()
        let (next, previous) = following.withLock { held in
            let task = start(id)
            return (task, exchange(&held, with: (id, task))?.task)
        }
        previous?.cancel()
        return next
    }

    fileprivate func admits(_ id: UUID) -> Bool { following.withLock { held in held?.id == id && !Task.isCancelled } }
    fileprivate func finish(_ id: UUID) { following.withLock { held in held = held?.id == id ? nil : held } }
}
