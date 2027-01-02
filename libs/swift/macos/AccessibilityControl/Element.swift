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
    public private(set) var priority: TaskPriority?
    public private(set) var messagingTimeout: Duration?

    package init(element: AXUIElement, client: AccessibilityClient, process: ProcessInstance?, owner: ProcessInstance? = nil) {
        (self.element, self.client, self.process) = (element, client, process)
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

    // --- [REQUESTS]

    public func requesting(priority: TaskPriority? = nil, timeout: Duration? = nil) -> Self {
        var element = self
        (element.priority, element.messagingTimeout) = (priority ?? self.priority, timeout ?? messagingTimeout)
        return element
    }

    func bind(_ raw: AXUIElement) throws(AccessibilityError) -> Self { try client.bind(raw).requesting(priority: priority, timeout: messagingTimeout) }

    func bind(_ value: AttributeValue<AXElementHandle>) throws(AccessibilityError) -> AttributeValue<Self> { try value.map { handle throws(AccessibilityError) in try bind(handle.element) } }

    func requestTimeout(limitedTo limit: Duration? = nil) -> Duration {
        switch (messagingTimeout ?? client.policy.messagingTimeout, limit) {
        case (let timeout, nil): timeout
        case (.zero, let limit?): limit
        case (let timeout, let limit?): min(timeout, limit)
        }
    }

    package func access<Value: Sendable>(
        priority: TaskPriority? = nil, ignoringCircuit: Bool = false, call: AccessibilityCall = .read, timeout: Duration? = nil, startingAt start: ContinuousClock.Instant? = nil,
        _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        let (start, interval) = (start ?? client.currentInstant(), requestTimeout(limitedTo: timeout))
        try client.requireOpen()
        try client.requireTime(interval, startingAt: start)
        let options = RequestOptions(
            priority: priority ?? self.priority ?? call.priority, ignoresCircuit: ignoringCircuit, call: call, timeout: interval, start: start, target: AXElementHandle(element), owner: owner)
        return try await client.worker(for: process).perform(options) { [element] () throws(AccessibilityError) in try operation(element) }
    }

    // --- [HIT_TESTING]

    public enum HitTestScope: Sendable { case target, targetThenSystemWide, systemWide }

    public func hitTest(at point: CGPoint, scope: HitTestScope = .target) async throws(AccessibilityError) -> (element: Self, systemWide: Bool)? {
        let (start, interval) = (client.currentInstant(), requestTimeout())
        func hit(_ source: Self) async throws(AccessibilityError) -> Self? {
            let worker = try client.worker(for: source.process)
            let application = Self(element: worker.application, client: client, process: source.process, owner: source.owner).requesting(priority: priority, timeout: interval)
            return try await application.access(startingAt: start) { raw throws(AccessibilityError) in try raw.element(at: point).map { found throws(AccessibilityError) in try bind(found) } }
        }
        func systemHit() async throws(AccessibilityError) -> (element: Self, systemWide: Bool)? {
            try receiver()
            let found = try await hit(client.systemWide)
            try receiver()
            return found.map { ($0, true) }
        }
        try AccessibilityError.require(Float(point.x).isFinite && Float(point.y).isFinite, .invalidValue(.rect(CGRect(origin: point, size: .zero))))
        let own = scope == .systemWide || process == nil ? nil : await Result { () async throws(AccessibilityError) in try await hit(self) }
        let end = ProcessRequests.deadline(after: interval, startingAt: start)
        let canFallBack = scope == .targetThenSystemWide && end.map { client.currentInstant() < $0 } != false
        return switch own {
        case nil,
            .success(nil)? where canFallBack, .failure(.notOpen)? where canFallBack, .failure(.unanswered)? where canFallBack:
            try await systemHit()
        case .success(let target)?: target.map { ($0, false) }
        case .failure(let error)?: throw error
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    init(resolving pid: pid_t, through calls: HostCalls = .live) throws(AccessibilityError) {
        self = try AccessibilityError.catching(calls.instance(pid), as: { (error: Errno) in error == .noSuchProcess ? .noSuchProcess : .system(error) })
    }

    @discardableResult func requireLiving(through calls: HostCalls = .live) throws(AccessibilityError) -> Self {
        let presence = try AccessibilityError.catching(calls.presence(self), as: AccessibilityError.system)
        try AccessibilityError.require(!presence.hasExited, .noSuchProcess)
        return self
    }
}
