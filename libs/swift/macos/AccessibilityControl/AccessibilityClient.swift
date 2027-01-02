public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import Concurrency
internal import Dispatch
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import OrderedCollections
public import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public final class AccessibilityClient: Sendable {
    @MemberwiseInit(.public) public struct Policy: Equatable, Sendable {
        public var messagingTimeout: Duration = .zero
        public var unresponsiveStallThreshold: Duration = .zero
        public var circuitBreakerFailureThreshold: Int = 0
        public var circuitBreakerCooldown: Duration = .zero
        public var maxConcurrentRequests: Int = ProcessInfo.processInfo.activeProcessorCount
        public var roleCacheCapacity: Int = 0
        public var valueDepth: Int = .max
        public var boundedValueItems: Int = .max

        func cleanupTimeout(for request: Duration?) -> Duration { request.flatMap { $0 > .zero ? $0 : nil } ?? max(.zero, messagingTimeout) }
    }

    private struct Lifetime {
        var registrations: [ProcessInstance?: (worker: ProcessRequests, exit: Task<Void, Never>?)] = [:]
        var isClosed = false
    }

    private struct SnapshotKey: Hashable, Sendable {
        let element: Element
        let request: ElementSnapshotRequest
        let timeout: Duration
    }

    public let policy: Policy
    package let currentInstant: @Sendable () -> ContinuousClock.Instant
    let calls: HostCalls
    private let lifetime = Mutex(Lifetime())
    private let makeWorker: @Sendable (ProcessInstance?) -> ProcessRequests

    public convenience init(policy: Policy = .init(), executor: (any TaskExecutor)? = nil, stall: @escaping @Sendable (pid_t) throws(AccessibilityError) -> Duration? = { _ in nil }) {
        self.init(policy: policy, executor: executor, stall: stall, clock: ContinuousClock())
    }

    init<C: Clock>(
        policy: Policy = .init(), executor: (any TaskExecutor)? = nil, stall: @escaping @Sendable (pid_t) throws(AccessibilityError) -> Duration? = { _ in nil }, clock: C, calls: HostCalls = .live
    ) where C.Instant == ContinuousClock.Instant {
        (self.policy, self.calls, currentInstant) = (policy, calls, { clock.now })
        makeWorker = { process in
            let pid = process?.pid ?? 0
            return ProcessRequests(pid: pid, policy: policy, executor: executor, stall: { () throws(AccessibilityError) in try stall(pid) }, clock: clock, identity: process, calls: calls)
        }
    }

    deinit { close() }

    public var systemWide: Element { Element(element: ProcessRequests.system, client: self, process: nil) }

    // --- [SYSTEM]

    public static func setSystemMessagingTimeout(_ timeout: Duration?) throws(AccessibilityError) {
        let value = timeout ?? .zero
        try AccessibilityError.require(value >= .zero, .init(.illegalArgument))
        try HostCalls.live.setTimeout(ProcessRequests.system, Float(value / .seconds(1))).check()
    }

    // --- [ELEMENTS]

    public func application(pid: pid_t) throws(AccessibilityError) -> Element { try application(ProcessInstance(resolving: pid, through: calls)) }

    public func application(_ process: ProcessInstance) throws(AccessibilityError) -> Element { try Element(element: worker(for: process).application, client: self, process: process) }

    public func application(_ application: NSRunningApplication) throws(AccessibilityError) -> Element {
        let pid = application.processIdentifier
        try AccessibilityError.require(pid > 0 && !application.isTerminated, .noSuchProcess)
        let process = try ProcessInstance(resolving: pid, through: calls)
        try AccessibilityError.require(NSRunningApplication(processIdentifier: pid) == application, .noSuchProcess)
        return try self.application(process)
    }

    public func element(_ raw: AXUIElement) throws(AccessibilityError) -> Element {
        let bound = try bind(raw)
        _ = try worker(for: bound.process)
        return bound
    }

    // --- [BINDING]

    func bind(_ raw: AXUIElement) throws(AccessibilityError) -> Element {
        let processes: (pid_t?, pid_t?) = raw == ProcessRequests.system ? (nil, nil) : calls.processes(raw)
        return switch processes {
        case (let owner?, let receiver?) where receiver != owner:
            try Element(element: raw, client: self, process: ProcessInstance(resolving: receiver, through: calls), owner: ProcessInstance(resolving: owner, through: calls))
        case (_, let pid?), (let pid?, nil): try Element(element: raw, client: self, process: ProcessInstance(resolving: pid, through: calls))
        case (nil, nil) where raw == ProcessRequests.system: systemWide
        case (nil, nil): throw .notOpen
        }
    }

    func resolveHandles(in value: AttributeValue<Element>, relativeTo parent: Element? = nil) throws(AccessibilityError) -> AttributeValue<AXElementHandle> {
        try value.map { target throws(AccessibilityError) in try target.handle(in: self, relativeTo: parent) }
    }

    // --- [PROCESSES]

    public func withDeadline<Value, Failure: Error>(in interval: Duration, _ body: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        try await ProcessRequests.withDeadline(currentInstant().advanced(by: interval), body)
    }

    func requireTime(_ interval: Duration, startingAt start: ContinuousClock.Instant) throws(AccessibilityError) {
        try AccessibilityError.require(interval >= .zero, .init(.illegalArgument))
        try AccessibilityError.require(ProcessRequests.deadline(after: interval, startingAt: start).map { currentInstant() < $0 } ?? true, .system(.timedOut))
    }

    package func worker(for pid: pid_t) throws(AccessibilityError) -> ProcessRequests { try worker(for: ProcessInstance(resolving: pid, through: calls)) }

    package func worker(for process: ProcessInstance?) throws(AccessibilityError) -> ProcessRequests {
        try process?.requireLiving(through: calls)
        return try lifetime.withLock { held throws(AccessibilityError) in
            switch (held.isClosed, held.registrations[process]) {
            case (true, _): throw .cancelled
            case (false, let registered?): return registered.worker
            case (false, nil):
                let worker = makeWorker(process)
                held.registrations[process] = (worker, process.map { watch($0, worker: worker) })
                return worker
            }
        }
    }

    private func watch(_ process: ProcessInstance, worker: ProcessRequests) -> Task<Void, Never> {
        Task.detached { [weak self, calls] in
            let exit = await Result { () async throws(Errno) in try await calls.exit(process) }
            switch exit {
            case .failure(.canceled) where Task.isCancelled: return
            case .failure(let error): worker.shutdown(.system(error))
            case .success: worker.shutdown(.noSuchProcess)
            }
            await worker.finish()
            let finished = self?.lifetime.withLock { held in held.registrations[process]?.worker === worker ? held.registrations.removeValue(forKey: process) : nil }
            extendLifetime(finished)
        }
    }

    public func resetCircuit(for process: ProcessInstance) { lifetime.withLock { $0.registrations[process]?.worker }?.resetCircuit() }

    package func forget(_ elements: some Sequence<AXUIElement>) {
        let removed = Array(elements)
        lifetime.withLock { $0.registrations.values }.forEach { $0.worker.forget(removed) }
    }

    // --- [BATCHES]

    public func snapshots(
        _ requests: [(element: Element, request: ElementSnapshotRequest)], priority: TaskPriority? = nil, maxConcurrent: Int? = nil, timeout: Duration? = nil
    ) async -> [Result<ElementSnapshot<Element>, AccessibilityError>] {
        let start = currentInstant()
        return await snapshots(binding: requests.map { (.success($0.element), $0.request) }, priority: priority, maxConcurrent: maxConcurrent, timeout: timeout, startingAt: start)
    }

    package func snapshots(
        binding requests: [(element: Result<Element, AccessibilityError>, request: ElementSnapshotRequest)], priority: TaskPriority? = nil, maxConcurrent: Int? = nil, timeout: Duration? = nil,
        startingAt start: ContinuousClock.Instant
    ) async -> [Result<ElementSnapshot<Element>, AccessibilityError>] {
        let results = await Self.ordered(
            requests, maxConcurrent: maxConcurrent ?? policy.maxConcurrentRequests,
            key: { [self] request throws(AccessibilityError) in
                let element = try request.element.get()
                try AccessibilityError.require(element.client === self, .notOpen)
                return SnapshotKey(element: element, request: request.request, timeout: element.requestTimeout(limitedTo: timeout))
            },
            { [self] (key: SnapshotKey) async throws(AccessibilityError) in
                try requireTime(key.timeout, startingAt: start)
                _ = try key.element.handle(in: self)
                return try await worker(for: key.element.process).read(
                    key.element, requesting: key.request, priority: priority ?? key.element.priority ?? Task.currentPriority, timeout: key.timeout, startingAt: start)
            })
        let delivery = Result(catching: requireOpen)
        return zip(requests, results).map { request, outcome in outcome.flatMap { deliver in delivery.flatMap { request.element.flatMap(deliver) } } }
    }

    package func access<Value: Sendable>(
        _ elements: [AXUIElement], priority: TaskPriority? = nil, maxConcurrent: Int? = nil, timeout: Duration? = nil,
        _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async -> [Result<Value, AccessibilityError>] {
        let start = currentInstant()
        return await Self.ordered(elements, maxConcurrent: maxConcurrent ?? policy.maxConcurrentRequests, key: bind) { element async throws(AccessibilityError) in
            try await element.access(priority: priority, timeout: timeout, startingAt: start, operation)
        }
    }

    static func ordered<Source, Key: Hashable & Sendable, Value: Sendable>(
        _ subjects: [Source], maxConcurrent: Int, key: (Source) throws(AccessibilityError) -> Key, _ operation: @escaping @Sendable (Key) async throws(AccessibilityError) -> Value
    ) async -> [Result<Value, AccessibilityError>] {
        var unique = OrderedSet<Key>()
        let positions = subjects.map { subject in Result { () throws(AccessibilityError) in try unique.append(key(subject)).index } }
        let outcomes = await unique.concurrentMap(maxConcurrent: max(1, maxConcurrent)) { key in await Result { () async throws(AccessibilityError) in try await operation(key) } }
        return positions.map { $0.flatMap { outcomes[$0] } }
    }

    // --- [LIFETIME]

    public static func withClient<Value, Failure: Error>(
        policy: Policy = .init(), executor: (any TaskExecutor)? = nil, stall: @escaping @Sendable (pid_t) throws(AccessibilityError) -> Duration? = { _ in nil },
        isolation _: isolated (any Actor)? = #isolation, _ body: (AccessibilityClient) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let client = AccessibilityClient(policy: policy, executor: executor, stall: stall)
        defer { await client.finish() }
        return try await body(client)
    }

    package func requireOpen() throws(AccessibilityError) {
        try AccessibilityError.checkCancellation()
        try AccessibilityError.require(!lifetime.withLock(\.isClosed), .cancelled)
    }

    public func close() {
        let registrations = lifetime.withLock { held in exchange(&held.isClosed, with: true) ? nil : held.registrations.values }
        let shutdown = registrations?.compactMap { $0.worker.beginShutdown(.cancelled) }
        registrations?.forEach { $0.exit?.cancel() }
        shutdown?.forEach { $0() }
    }

    public func finish() async {
        close()
        await withTaskCancellationShield {
            await lifetime.withLock { $0.registrations.values }.concurrentForEach { worker, exit in
                await worker.finish()
                await exit?.value
            }
        }
        extendLifetime(lifetime.withLock { exchange(&$0.registrations, with: [:]) })
    }
}
