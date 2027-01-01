@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import CoreGraphics
internal import Encoding
public import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@dynamicMemberLookup public struct Element: Hashable, Sendable {
    package let element: AXUIElement
    package let client: AccessibilityClient
    public let process: ProcessInstance?
    package let owner: ProcessInstance?
    let messagingTimeout: Duration?

    package init(element: AXUIElement, client: AccessibilityClient, process: ProcessInstance?, owner: ProcessInstance? = nil, messagingTimeout: Duration? = nil) {
        (self.element, self.client, self.process, self.messagingTimeout) = (element, client, process, messagingTimeout)
        self.owner = owner == process ? nil : owner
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

    @discardableResult package func receiver() throws(AccessibilityError) -> ProcessInstance? {
        try owner?.requireLiving(through: client.calls)
        try process?.requireLiving(through: client.calls)
        return process
    }

    package func handle(in client: AccessibilityClient, relativeTo parent: Element? = nil) throws(AccessibilityError) -> AXElementHandle {
        let isPeer = parent.map { $0.client === client && process != nil && process == $0.process && owner == $0.owner } ?? true
        try AccessibilityError.require(self.client === client && isPeer, .notOpen)
        try client.requireOpen()
        try receiver()
        return AXElementHandle(element)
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
        at point: CGPoint, fallingBackToSystem: Bool = false, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> Self? {
        let (start, interval) = (client.currentInstant(), requestTimeout(limitedTo: timeout))
        func hit(_ source: Self) async throws(AccessibilityError) -> Self? {
            try client.requireOpen()
            try client.requireTime(interval, startingAt: start)
            let worker = try client.worker(for: source.process)
            let application = AXElementHandle(worker.application)
            let options = RequestOptions(priority: priority, timeout: interval, start: start, target: application, owner: source.owner)
            return try await worker.perform(options) { [client] () throws(AccessibilityError) in try application.element.element(at: point).map(client.bind) }
        }
        func systemHit() async throws(AccessibilityError) -> Self? {
            try receiver()
            let found = try await hit(client.systemWide)
            try receiver()
            return found
        }
        do throws(AccessibilityError) {
            try AccessibilityError.require(Float(point.x).isFinite && Float(point.y).isFinite, .invalidValue(.rect(CGRect(origin: point, size: .zero))))
            let own = await Result { () async throws(AccessibilityError) in try await hit(self) }
            switch own {
            case .success(nil), .failure(.notOpen), .failure(.unanswered):
                let end = ProcessRequests.deadline(after: interval, startingAt: start)
                let fallback = fallingBackToSystem && process != nil && (end.map { client.currentInstant() < $0 } ?? true)
                return try await fallback ? systemHit() : own.get()
            default: return try own.get()
            }
        } catch { throw error.located(file: file, line: line) }
    }

    // --- [REQUESTS]

    package func access<Value: Sendable>(
        priority: AccessibilityClient.Priority = .medium, ignoringCircuit: Bool = false, call: AccessibilityCall = .read, timeout: Duration? = nil, startingAt start: ContinuousClock.Instant? = nil,
        _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        let start = start ?? client.currentInstant()
        let interval = requestTimeout(limitedTo: timeout)
        try client.requireOpen()
        try client.requireTime(interval, startingAt: start)
        let options = RequestOptions(priority: priority, ignoresCircuit: ignoringCircuit, call: call, timeout: interval, start: start, target: AXElementHandle(element), owner: owner)
        return try await client.worker(for: process).perform(options) { [element] () throws(AccessibilityError) in try operation(element) }
    }

    func reading<Value: Sendable>(
        priority: AccessibilityClient.Priority, call: AccessibilityCall = .read, timeout: Duration?, file: StaticString, line: UInt,
        _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        do throws(AccessibilityError) { return try await access(priority: priority, call: call, timeout: timeout, operation) } catch { throw error.located(file: file, line: line) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    init(resolving pid: pid_t, through calls: HostCalls = .live) throws(AccessibilityError) {
        self = try AccessibilityError.catching(calls.instance(pid), as: { (error: Errno) in error == .noSuchProcess ? .noSuchProcess : .system(error) })
    }

    @discardableResult func requireLiving(through calls: HostCalls = .live) throws(AccessibilityError) -> Self {
        let presence = try AccessibilityError.catching(calls.presence(self), as: AccessibilityError.system)
        try AccessibilityError.require(presence == .living, .noSuchProcess)
        return self
    }
}
