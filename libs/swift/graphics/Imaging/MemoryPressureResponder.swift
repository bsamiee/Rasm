internal import Concurrency
public import Host
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum PressurePolicy: Sendable {
    case manual
    case automatic
}

public final class PressureSubscription: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    public init() {}

    deinit { stop() }

    fileprivate func follow(_ next: Task<Void, Never>) -> Task<Void, Never> {
        task.withLock { held in exchange(&held, with: next) }?.cancel()
        return next
    }

    fileprivate func stop() { task.withLock { held in held.take() }?.cancel() }
}

public protocol MemoryPressureResponder: AnyObject, Sendable {
    associatedtype Released
    var pressure: PressureSubscription { get }
    @discardableResult func applyMemoryPressure(_ level: MemoryPressure) async -> Released
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MemoryPressureResponder {
    public func observeSystemPressure() { observePressure(MemoryPressure.levels().filter { level in level > .normal }) }

    @discardableResult public func observePressure<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.follow(Task { [weak self] in await levels.prefix(while: { _ in !Task.isCancelled }).forEach { level in _ = await self?.applyMemoryPressure(level) } })
    }

    public func stopObservingPressure() { pressure.stop() }

    func observePressure(by policy: PressurePolicy) {
        switch policy {
        case .manual: ()
        case .automatic: observeSystemPressure()
        }
    }
}
