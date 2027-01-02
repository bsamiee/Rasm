internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct WindowAccess: Sendable {
    enum Action: Hashable, Sendable {
        case position(CGPoint)
        case size(CGSize)
        case raise
        case system(SystemWindowAction, menuSearchDepth: Int? = nil)
    }

    let frame: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> CGRect?
    let isSettable: @Sendable (NSAccessibility.Attribute, CGWindowID, pid_t) throws(WindowServerError) -> Bool
    let send: @Sendable (Action, CGWindowID, pid_t) throws(WindowServerError) -> Void
    let enhancedUserInterface: @Sendable (pid_t) throws(WindowServerError) -> Bool
    let setEnhancedUserInterface: @Sendable (Bool, pid_t) throws(WindowServerError) -> Void
    var currentInstant: @Sendable () -> ContinuousClock.Instant = { .now }
    var workers: (@Sendable (pid_t) throws(WindowServerError) -> ProcessRequests)?
    var processes: WindowProcesses?
    var target: Element?
    var control: Element?
    var canResize: Bool?

    static func live(in client: AccessibilityClient, policy: ServerConnection.WindowPolicy = .init()) -> Self {
        hosted(
            by: { pid throws(WindowServerError) in try WindowServerError.catching { try client.worker(for: pid) } }, currentInstant: client.currentInstant, processes: WindowProcesses(policy: policy))
    }

    static func targeted(_ element: Element, windowID: CGWindowID, through worker: ProcessRequests, role: NSAccessibility.Role?) -> Self {
        var access = hosted(by: bound(to: worker), currentInstant: worker.currentInstant, target: (element, windowID))
        access.control = role == .window ? nil : element
        return access
    }

    func incumbent(for pid: pid_t) throws(WindowServerError) -> Self {
        switch (try workers?(pid), processes) {
        case (let worker?, let processes?): return .hosted(by: Self.bound(to: worker), currentInstant: currentInstant, processes: processes)
        case (let worker?, nil):
            var access = self
            access.workers = Self.bound(to: worker)
            return access
        case (nil, _): return self
        }
    }

    func perform<Value: Sendable>(
        pid: pid_t, priority: TaskPriority = .high, ignoringCircuit: Bool = false, call: AccessibilityCall = .read, timeout: Duration? = nil,
        operation: @escaping @Sendable () throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        try WindowServerError.require(timeout.map { $0 >= .zero } != false, .accessibility(.init(.illegalArgument)))
        let start = currentInstant()
        let worker = try target == nil ? workers?(pid) : nil
        let limit = worker.flatMap { worker in worker.policy.messagingTimeout == .zero ? nil : worker.policy.messagingTimeout }
        let outcome: Result<Value, WindowServerError> =
            switch (target, worker) {
            case (let target?, _):
                try await WindowServerError.catching {
                    try await target.access(priority: priority, ignoringCircuit: ignoringCircuit, call: call, timeout: timeout, startingAt: start) { _ in Result(catching: operation) }
                }
            case (nil, let worker?):
                try await WindowServerError.catching {
                    try await worker.perform(priority: priority, ignoringCircuit: ignoringCircuit, call: call, timeout: [timeout, timeout.flatMap { _ in limit }].compacted().min(), startingAt: start)
                    { Result(catching: operation) }
                }
            case (nil, nil): Result(catching: operation)
            }
        return try outcome.get()
    }

    private static func bound(to worker: ProcessRequests) -> @Sendable (pid_t) throws(WindowServerError) -> ProcessRequests {
        { requested throws(WindowServerError) in
            try WindowServerError.require(requested == worker.pid, .noSuchProcess)
            try worker.identity?.requireLiving()
            return worker
        }
    }

    private static func hosted(
        by workers: @escaping @Sendable (pid_t) throws(WindowServerError) -> ProcessRequests, currentInstant: @escaping @Sendable () -> ContinuousClock.Instant, processes: WindowProcesses? = nil,
        target: (element: Element, id: CGWindowID)? = nil
    ) -> Self {
        @Sendable func access<Value: Sendable>(
            _ id: CGWindowID?, _ pid: pid_t, call: AccessibilityCall = .read, _ body: @escaping @Sendable (AXUIElement, ProcessRequests) throws(AccessibilityError) -> Value
        ) throws(WindowServerError) -> Value? {
            let worker = try workers(pid)
            return try worker.performSync(call: call) { () throws(AccessibilityError) -> Value? in
                switch (id, target) {
                case (nil, _): return try body(worker.application, worker)
                case (let id?, let target?) where target.id == id && worker.identity != nil && target.element.process == worker.identity:
                    _ = try target.element.receiver()
                    return try body(target.element.element, worker)
                case (.some, .some): throw .notOpen
                case (let id?, nil): return try processes?.windows(through: worker).read(id) { element throws(AccessibilityError) in try body(element, worker) }
                }
            }.mapError(WindowServerError.init).get()
        }

        return Self(
            frame: { id, pid throws(WindowServerError) in try access(id, pid) { window, _ throws(AccessibilityError) in try window.frame }.flatMap(\.self) },
            isSettable: { attribute, id, pid throws(WindowServerError) in
                try WindowServerError.require(access(id, pid) { window, _ throws(AccessibilityError) in try window.isSettable(attribute) }, or: .absent)
            },
            send: { action, id, pid throws(WindowServerError) in
                let windowID: CGWindowID? =
                    switch action {
                    case .system(.minimizeAll, _): nil
                    case .position, .size, .raise, .system: id
                    }
                let sent: Void? = try access(windowID, pid, call: .action) { element, worker throws(AccessibilityError) in
                    switch action {
                    case .position(let origin): try element.set(.position, to: .point(value: origin))
                    case .size(let size): try element.set(.size, to: .size(value: size))
                    case .raise: _ = try element.perform(.raise)
                    case .system(let command, let depth): try command.perform(on: element, windowID: windowID, through: worker, menuDepth: depth ?? processes?.policy.menuSearchDepth ?? 0)
                    }
                }
                try WindowServerError.require(sent, or: .absent)
            },
            enhancedUserInterface: { pid throws(WindowServerError) in
                let flag = try access(nil, pid) { application, _ throws(AccessibilityError) in try application.observation(of: .enhancedUserInterface).requiredValue().flag.required() }
                return try WindowServerError.require(flag, or: .unanswered)
            },
            setEnhancedUserInterface: { enabled, pid throws(WindowServerError) in
                _ = try access(nil, pid, call: .action) { application, _ throws(AccessibilityError) in try application.set(.enhancedUserInterface, to: .bool(value: enabled)) }
            }, currentInstant: currentInstant, workers: workers, processes: processes, target: target?.element)
    }
}

final class WindowProcesses: Sendable {
    private struct State {
        var active: [ObjectIdentifier: (windows: ProcessWindows, unsubscribe: @Sendable () -> Void)]? = [:]
        var retiring: [Deferred<Void, Never>] = []

        mutating func retire(_ key: ObjectIdentifier) -> ProcessWindows? {
            let windows = active?.removeValue(forKey: key)?.windows
            retiring = retiring.filter { !$0.isResolved } + [windows?.retired].compactMap(\.self)
            return windows
        }
    }

    let policy: ServerConnection.WindowPolicy
    private let state = Mutex(State())

    init(policy: ServerConnection.WindowPolicy) { self.policy = policy }

    func invalidate(_ id: CGWindowID) { state.withLock { $0.active?.values.map(\.windows) }?.forEach { $0.invalidate(id) } }

    func windows(through worker: ProcessRequests) throws(AccessibilityError) -> ProcessWindows {
        let key = ObjectIdentifier(worker)
        return try state.withLock { held throws(AccessibilityError) in
            switch try held.active.required(or: .cancelled)[key] {
            case let registered?: return registered.windows
            case nil:
                try AccessibilityError.require(worker.identity != nil, .noSuchProcess)
                let windows = ProcessWindows(worker: worker, policy: policy)
                let join: @Sendable () async -> Void = { [retired = windows.retired] in _ = await retired.wait() }
                held.active?[key] = (windows, try worker.onClose(joining: join) { [weak self] _ in self?.state.withLock { $0.retire(key) }?.retire() })
                return windows
            }
        }
    }

    func finish() async {
        let (active, retiring) = state.withLock { held in (held.active.take() ?? [:], exchange(&held.retiring, with: [])) }
        active.values.forEach { windows, unsubscribe in
            unsubscribe()
            windows.retire()
        }
        await (active.values.map(\.windows.retired) + retiring).async.forEach { _ = await $0.wait() }
    }
}
