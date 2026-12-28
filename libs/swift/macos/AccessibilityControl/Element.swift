@unsafe @preconcurrency public import ApplicationServices.HIServices
package import Concurrency
internal import CoreGraphics
public import Processes

// --- [TYPES] ---------------------------------------------------------------------------

@dynamicMemberLookup public struct Element: Hashable, Sendable {
    package let element: AXUIElement
    package let client: AccessibilityClient
    public let process: ProcessInstance?
    package let owner: ProcessInstance?
    let messagingTimeout: Duration?

    package init(element: AXUIElement, client: AccessibilityClient, process: ProcessInstance?, owner: ProcessInstance? = nil, messagingTimeout: Duration? = nil) {
        (self.element, self.client, self.process, self.messagingTimeout) = (element, client, process, messagingTimeout)
        self.owner =
            switch owner {
            case process: nil
            default: owner
            }
    }

    public var rawValue: AXUIElement { element }
    public var applicationProcess: ProcessInstance? { owner ?? process }

    // --- [IDENTITY]

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.client === rhs.client && lhs.process == rhs.process && lhs.owner == rhs.owner && lhs.element == rhs.element }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(client))
        hasher.combine(process)
        hasher.combine(owner)
        hasher.combine(element)
    }

    package func receiver() throws(AccessibilityError) -> ProcessInstance? {
        try owner?.requireLiving()
        try process?.requireLiving()
        return process
    }

    // --- [MESSAGING_TIMEOUT]

    public func withMessagingTimeout(_ timeout: Duration?) -> Self { Self(element: element, client: client, process: process, owner: owner, messagingTimeout: timeout) }

    func requestTimeout(limitedTo limit: Duration?) -> Duration {
        switch (messagingTimeout ?? client.policy.messagingTimeout, limit) {
        case (let timeout, nil): timeout
        case (.zero, let limit?): limit
        case (let timeout, let limit?): min(timeout, limit)
        }
    }

    // --- [HIT_TESTING]

    public func element(
        at point: CGPoint, fallingBackToSystem: Bool = false, priority: AccessibilityClient.Priority = .medium, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> Self? {
        do throws(AccessibilityError) {
            switch (Float(point.x), Float(point.y)) {
            case (let x, let y) where x.isFinite && y.isFinite:
                let (started, timeout) = (ContinuousClock.now, requestTimeout(limitedTo: nil))
                func hit(_ target: Self) async throws(AccessibilityError) -> Self? {
                    let worker = try client.worker(for: target.process)
                    return try await worker.access(worker.application, owner: target.owner, priority: priority, timeout: timeout, startingAt: started) { [client] raw throws(AccessibilityError) in
                        try raw.element(at: point).map(client.bind)
                    }
                }
                let result = await Result { () async throws(AccessibilityError) in try await hit(self) }
                switch (fallingBackToSystem && process != nil && (timeout == .zero || started.duration(to: .now) < timeout), result) {
                case (true, .success(nil)), (true, .failure(.notOpen)), (true, .failure(.unanswered)): return try await hit(client.systemWide)
                default: return try result.get()
                }
            default: throw .invalidValue(.rect(CGRect(origin: point, size: .zero)))
            }
        } catch { throw error.located(file: file, line: line) }
    }

    // --- [REQUESTS]

    package func access<Value: Sendable>(
        priority: AccessibilityClient.Priority = .medium, call: AccessibilityCall = .read, timeout: Duration? = nil, _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value { try await access(priority: priority, call: call, timeout: timeout, mapping: { $0 }, observing: { $0 }, operation) }

    package func access<Value: Sendable, Failure: CancellableError>(
        priority: AccessibilityClient.Priority = .medium, call: AccessibilityCall = .read, timeout: Duration? = nil, mapping: @escaping @Sendable (AccessibilityError) -> Failure,
        observing: @escaping @Sendable (Failure) -> AccessibilityError?, _ operation: @escaping @Sendable (AXUIElement) throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let worker = try Result { () throws(AccessibilityError) in try client.worker(for: process) }.mapError(mapping).get()
        return try await worker.access(element, owner: owner, priority: priority, call: call, timeout: requestTimeout(limitedTo: timeout), mapping: mapping, observing: observing, operation)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    func requireLiving() throws(AccessibilityError) {
        switch Result(catching: presence) {
        case .success(.living): ()
        case .success: throw .noSuchProcess
        case .failure(let error): throw .system(error)
        }
    }
}
