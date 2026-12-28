internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import MemberwiseInit
internal import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class WindowProcesses: Sendable {
    private struct Registration: Sendable {
        let windows: ProcessWindows
        let cancel: @Sendable () -> Void

        func release() {
            cancel()
            windows.invalidate()
        }
    }

    let policy: ServerConnection.WindowPolicy
    private let processes = Mutex<[ObjectIdentifier: Registration]?>([:])

    init(policy: ServerConnection.WindowPolicy) { self.policy = policy }

    deinit { invalidate() }

    func invalidate() { processes.withLock { $0.take() }?.values.forEach { $0.release() } }

    func invalidate(_ id: CGWindowID) { processes.withLock { $0?.values.map(\.windows) }?.forEach { $0.invalidate(id) } }

    func windows(through worker: ProcessRequests) throws(AccessibilityError) -> ProcessWindows {
        let key = ObjectIdentifier(worker)
        return try processes.withLock { held throws(AccessibilityError) in
            switch (held, held?[key], worker.identity) {
            case (nil, _, _): throw .cancelled
            case (_, let registered?, _): return registered.windows
            case (_, nil, let identity?):
                let windows = ProcessWindows(process: identity, worker: worker, policy: policy)
                let cancel = try worker.onClose { [weak self] reason in self?.processes.withLock { $0?.removeValue(forKey: key) }?.windows.invalidate(throwing: reason) }
                held?[key] = Registration(windows: windows, cancel: cancel)
                return windows
            case (_, nil, nil): throw .noSuchProcess
            }
        }
    }
}

struct WindowAccess: Sendable {
    enum Action: Hashable, Sendable {
        case position(CGPoint)
        case size(CGSize)
        case raise
        case system(SystemWindowAction)
    }

    let frame: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> CGRect?
    let isSettable: @Sendable (NSAccessibility.Attribute, CGWindowID, pid_t) throws(WindowServerError) -> Bool
    let send: @Sendable (Action, CGWindowID, pid_t) throws(WindowServerError) -> Void
    let enhancedUserInterface: @Sendable (pid_t) throws(WindowServerError) -> Bool
    let setEnhancedUserInterface: @Sendable (Bool, pid_t) throws(WindowServerError) -> Void
    var workers: (@Sendable (pid_t) throws(WindowServerError) -> ProcessRequests)?
    var processes: WindowProcesses?
    var target: Element?
    var control: Element?

    static func live(in client: AccessibilityClient, policy: ServerConnection.WindowPolicy = .init()) -> Self {
        hosted(by: { pid throws(WindowServerError) in try WindowServerError.catching { try client.worker(for: pid) } }, processes: WindowProcesses(policy: policy))
    }

    static func targeted(_ element: Element, windowID: CGWindowID, through worker: ProcessRequests, role: NSAccessibility.Role?) -> Self {
        var access = hosted(by: bound(to: worker), target: (element, windowID))
        access.control =
            switch role {
            case .window?: nil
            default: element
            }
        return access
    }

    private static func bound(to worker: ProcessRequests) -> @Sendable (pid_t) throws(WindowServerError) -> ProcessRequests {
        { requested throws(WindowServerError) in
            switch requested {
            case worker.pid where worker.identity?.hasExited != true: worker
            default: throw .noSuchProcess
            }
        }
    }

    func incumbent(for pid: pid_t) throws(WindowServerError) -> Self {
        switch (try workers?(pid), processes) {
        case (let worker?, let processes?): return .hosted(by: Self.bound(to: worker), processes: processes)
        case (let worker?, nil):
            var access = self
            access.workers = Self.bound(to: worker)
            return access
        case (nil, _): return self
        }
    }

    func invalidate() { processes?.invalidate() }

    private static func hosted(
        by workers: @escaping @Sendable (pid_t) throws(WindowServerError) -> ProcessRequests, processes: WindowProcesses? = nil, target: (element: Element, id: CGWindowID)? = nil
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
            frame: { id, pid throws(WindowServerError) in
                try access(id, pid) { window, _ throws(AccessibilityError) in
                    let read = try window.attributes([.position, .size]).answered()
                    let (position, size) = try (read.value(.position)?.point, read.value(.size)?.size)
                    return position.flatMap { position in size.map { CGRect(origin: position, size: $0) } }
                }.flatMap(\.self)
            }, isSettable: { attribute, id, pid throws(WindowServerError) in try access(id, pid) { window, _ throws(AccessibilityError) in try window.isSettable(attribute) } ?? false },
            send: { action, id, pid throws(WindowServerError) in
                let windowID: CGWindowID? =
                    switch action {
                    case .system(.minimizeAll): nil
                    default: id
                    }
                let sent: Void? = try access(windowID, pid, call: .action) { element, worker throws(AccessibilityError) in
                    switch action {
                    case .position(let origin): try element.set(.position, to: .point(value: origin))
                    case .size(let size): try element.set(.size, to: .size(value: size))
                    case .raise: try element.perform(.raise)
                    case .system(let command): try command.perform(on: element, windowID: windowID, through: worker, menuDepth: processes?.policy.menuSearchDepth ?? 0)
                    }
                }
                switch sent {
                case .some: ()
                case nil: throw .absent
                }
            },
            enhancedUserInterface: { pid throws(WindowServerError) in
                try access(nil, pid) { application, _ throws(AccessibilityError) in try application.value(.enhancedUserInterface)?.requiredFlag() }.flatMap(\.self) ?? false
            },
            setEnhancedUserInterface: { enabled, pid throws(WindowServerError) in
                _ = try access(nil, pid, call: .action) { application, _ throws(AccessibilityError) in try application.set(.enhancedUserInterface, to: .bool(value: enabled)) }
            }, workers: workers, processes: processes, target: target?.element)
    }

    func perform<Value: Sendable>(
        pid: pid_t, priority: AccessibilityClient.Priority = .high, ignoringCircuit: Bool = false, call: AccessibilityCall = .read, timeout: Duration? = nil,
        operation: @escaping @Sendable () throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        switch (target, ignoringCircuit, try workers?(pid)) {
        case (let target?, false, _):
            return try await target.access(priority: priority, call: call, timeout: timeout, mapping: WindowServerError.init, observing: Self.accessibilityFailure) { _ throws(WindowServerError) in
                try operation()
            }
        case (_, _, let worker?):
            let limit = worker.policy.messagingTimeout
            let allowance = timeout.map { time in
                switch limit {
                case .zero: time
                default: min(time, limit)
                }
            }
            return try await worker.perform(
                priority: priority, ignoringCircuit: ignoringCircuit, call: call, timeout: allowance, startingAt: worker.currentInstant(), mapping: WindowServerError.init,
                observing: Self.accessibilityFailure, operation: operation)
        case (_, _, nil): return try operation()
        }
    }

    private static func accessibilityFailure(_ error: WindowServerError) -> AccessibilityError? {
        switch error {
        case .accessibilityResponse(let response): response
        case .privacy(let error): .privacy(error)
        case .accessibility(let status): .accessibility(status)
        case .unanswered: .unanswered
        case .unansweredMayHaveRun: .unansweredMayHaveRun
        case .noSuchProcess: .noSuchProcess
        case .notOpen: .notOpen
        case .unresponsive(let stall): .unresponsive(stall: stall)
        case .circuitOpen(let retryAfter): .circuitOpen(retryAfter: retryAfter)
        case .cancelled: .cancelled
        case .recoveryPending(let causes), .aggregate(let causes): causes.lazy.compactMap { accessibilityFailure($0) }.first(where: \.isUnanswered)
        default: nil
        }
    }
}
