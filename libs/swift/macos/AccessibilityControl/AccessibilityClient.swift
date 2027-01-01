public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency public import CoreFoundation
internal import Dispatch
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import OrderedCollections
public import Privacy
public import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public final class AccessibilityClient: Sendable {
    public enum Priority: Comparable, CaseIterable, Sendable {
        case low
        case medium
        case high

        var executor: DispatchQueue {
            switch self {
            case .low: .global(qos: .utility)
            case .medium: .global(qos: .userInitiated)
            case .high: .global(qos: .userInteractive)
            }
        }
    }

    @MemberwiseInit(.public) public struct Policy: Equatable, Sendable {
        public var messagingTimeout: Duration = .seconds(1)
        public var unresponsiveStallThreshold: Duration = .seconds(1)
        public var circuitBreakerFailureThreshold: Int = 3
        public var circuitBreakerCooldown: Duration = .seconds(5)
        public var maxConcurrentRequests: Int = ProcessInfo.processInfo.activeProcessorCount
        public var roleCacheCapacity: Int = 16_384
        public var valueDepth: Int = 128
        public var boundedValueItems: Int = 16_384

        func cleanupTimeout(for request: Duration? = nil) -> Duration {
            switch request ?? messagingTimeout {
            case ...Duration.zero: Self().messagingTimeout
            case let timeout: timeout
            }
        }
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

    public convenience init(policy: Policy = .init(), stall: @escaping @Sendable (pid_t) throws(AccessibilityError) -> Duration? = { _ in nil }) {
        self.init(policy: policy, stall: stall, clock: ContinuousClock())
    }

    init<C: Clock>(policy: Policy = .init(), stall: @escaping @Sendable (pid_t) throws(AccessibilityError) -> Duration? = { _ in nil }, clock: C, calls: HostCalls = .live)
    where C.Instant == ContinuousClock.Instant {
        (self.policy, self.calls, currentInstant) = (policy, calls, { clock.now })
        makeWorker = { process in
            let pid = process?.pid ?? 0
            return ProcessRequests(pid: pid, policy: policy, stall: { () throws(AccessibilityError) in try stall(pid) }, clock: clock, identity: process, calls: calls)
        }
    }

    deinit { close() }

    public var systemWide: Element { Element(element: ProcessRequests.system, client: self, process: nil) }

    // --- [SYSTEM]

    public static func permission(for bundleIdentifiers: [String] = []) -> Permission { .accessibility(of: bundleIdentifiers) }

    public static func setSystemMessagingTimeout(_ timeout: Duration?, file: StaticString = #fileID, line: UInt = #line) throws(AccessibilityError) {
        do throws(AccessibilityError) {
            let value = timeout ?? .zero
            try AccessibilityError.require(value >= .zero, .init(.illegalArgument))
            try HostCalls.live.setTimeout(ProcessRequests.system, Float(value / .seconds(1))).check()
        } catch { throw error.located(file: file, line: line) }
    }

    // --- [ELEMENTS]

    public func application(pid: pid_t, file: StaticString = #fileID, line: UInt = #line) throws(AccessibilityError) -> Element {
        do throws(AccessibilityError) { return try application(ProcessInstance(resolving: pid, through: calls), file: file, line: line) } catch { throw error.located(file: file, line: line) }
    }

    public func application(_ process: ProcessInstance, file: StaticString = #fileID, line: UInt = #line) throws(AccessibilityError) -> Element {
        do throws(AccessibilityError) { return try Element(element: worker(for: process).application, client: self, process: process) } catch { throw error.located(file: file, line: line) }
    }

    public func application(_ application: NSRunningApplication, file: StaticString = #fileID, line: UInt = #line) throws(AccessibilityError) -> Element {
        do throws(AccessibilityError) {
            let pid = application.processIdentifier
            try AccessibilityError.require(pid > 0 && !application.isTerminated, .noSuchProcess)
            let process = try ProcessInstance(resolving: pid, through: calls)
            try AccessibilityError.require(NSRunningApplication(processIdentifier: pid) == application, .noSuchProcess)
            return try self.application(process, file: file, line: line)
        } catch { throw error.located(file: file, line: line) }
    }

    public func element(_ raw: AXUIElement, file: StaticString = #fileID, line: UInt = #line) throws(AccessibilityError) -> Element {
        do throws(AccessibilityError) {
            let bound = try bind(raw)
            _ = try worker(for: bound.process)
            return bound
        } catch { throw error.located(file: file, line: line) }
    }

    public func element(erased value: CFTypeRef, file: StaticString = #fileID, line: UInt = #line) throws(AccessibilityError) -> Element {
        try element(AXUIElement.decode(value).required(or: .malformed.located(file: file, line: line)), file: file, line: line)
    }

    // --- [BINDING]

    func bind(_ raw: AXUIElement) throws(AccessibilityError) -> Element {
        switch raw {
        case ProcessRequests.system: systemWide
        default:
            switch calls.processes(raw) {
            case (let owner?, let receiver?) where receiver != owner:
                try Element(element: raw, client: self, process: ProcessInstance(resolving: receiver, through: calls), owner: ProcessInstance(resolving: owner, through: calls))
            case (_, let pid?), (let pid?, nil): try Element(element: raw, client: self, process: ProcessInstance(resolving: pid, through: calls))
            case (nil, nil): throw .notOpen
            }
        }
    }

    func bind(_ value: AttributeValue<AXElementHandle>) throws(AccessibilityError) -> AttributeValue<Element> { try value.map { handle throws(AccessibilityError) in try bind(handle.element) } }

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
        _ requests: [(element: Element, request: ElementSnapshotRequest)], priority: Priority = .medium, maxConcurrent: Int? = nil, timeout: Duration? = nil, file: StaticString = #fileID,
        line: UInt = #line
    ) async -> [Result<ElementSnapshot<Element>, AccessibilityError>] {
        let start = currentInstant()
        return await snapshots(
            binding: requests.map { (.success($0.element), $0.request) }, priority: priority, maxConcurrent: maxConcurrent, timeout: timeout, startingAt: start, file: file, line: line)
    }

    package func snapshots(
        binding requests: [(element: Result<Element, AccessibilityError>, request: ElementSnapshotRequest)], priority: Priority = .medium, maxConcurrent: Int? = nil, timeout: Duration? = nil,
        startingAt start: ContinuousClock.Instant, file: StaticString = #fileID, line: UInt = #line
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
                return try await worker(for: key.element.process).read(key.element, requesting: key.request, priority: priority, timeout: key.timeout, startingAt: start)
            })
        let delivery = Result(catching: requireOpen)
        return zip(requests, results).map { request, outcome in outcome.flatMap { deliver in delivery.flatMap { request.element.flatMap(deliver) } }.mapError { $0.located(file: file, line: line) } }
    }

    package func access<Value: Sendable>(
        _ elements: [AXUIElement], priority: Priority = .medium, maxConcurrent: Int? = nil, timeout: Duration? = nil, _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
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
        policy: Policy = .init(), stall: @escaping @Sendable (pid_t) throws(AccessibilityError) -> Duration? = { _ in nil }, isolation _: isolated (any Actor)? = #isolation,
        _ body: (AccessibilityClient) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let client = AccessibilityClient(policy: policy, stall: stall)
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
