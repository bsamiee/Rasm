public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency public import CoreFoundation
internal import Dispatch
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
        public var maxConcurrentRequests: Int = min(max(4, ProcessInfo.processInfo.activeProcessorCount), 8)
        public var roleCacheCapacity: Int = 16_384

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
    private let lifetime = Mutex(Lifetime())
    private let stall: @Sendable (pid_t) throws(AccessibilityError) -> Duration?

    public init(policy: Policy = .init(), stall: @escaping @Sendable (pid_t) throws(AccessibilityError) -> Duration? = { _ in nil }) { (self.policy, self.stall) = (policy, stall) }

    deinit { close() }

    public var systemWide: Element { Element(element: ProcessRequests.system, client: self, process: nil) }

    public static func withClient<Value, Failure: Error>(
        policy: Policy = .init(), stall: @escaping @Sendable (pid_t) throws(AccessibilityError) -> Duration? = { _ in nil }, isolation _: isolated (any Actor)? = #isolation,
        _ body: (AccessibilityClient) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let client = Self(policy: policy, stall: stall)
        defer { await client.finish() }
        return try await body(client)
    }

    // --- [SYSTEM]

    public static func permission(for bundleIdentifiers: [String] = []) -> Permission { .accessibility(of: bundleIdentifiers) }

    public static func setSystemMessagingTimeout(_ timeout: Duration?, file: StaticString = #fileID, line: UInt = #line) throws(AccessibilityError) {
        do throws(AccessibilityError) { try ProcessRequests.setTimeout(timeout ?? .zero, on: ProcessRequests.system).check(process: nil) } catch { throw error.located(file: file, line: line) }
    }

    // --- [ELEMENTS]

    public func application(pid: pid_t, file: StaticString = #fileID, line: UInt = #line) throws(AccessibilityError) -> Element {
        do throws(AccessibilityError) { return try application(Self.process(pid), file: file, line: line) } catch { throw error.located(file: file, line: line) }
    }

    public func application(_ process: ProcessInstance, file: StaticString = #fileID, line: UInt = #line) throws(AccessibilityError) -> Element {
        do throws(AccessibilityError) { return try Element(element: worker(for: process).application, client: self, process: process) } catch { throw error.located(file: file, line: line) }
    }

    public func application(_ application: NSRunningApplication, file: StaticString = #fileID, line: UInt = #line) throws(AccessibilityError) -> Element {
        do throws(AccessibilityError) {
            let pid = application.processIdentifier
            switch (pid, application.isTerminated) {
            case (1..., false):
                let process = try Self.process(pid)
                return switch NSRunningApplication(processIdentifier: pid) {
                case application: try self.application(process, file: file, line: line)
                default: throw .noSuchProcess
                }
            default: throw .noSuchProcess
            }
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
        switch AXUIElement.decode(value) {
        case let raw?: try element(raw, file: file, line: line)
        case nil: throw AccessibilityError.malformed.located(file: file, line: line)
        }
    }

    func bind(_ raw: AXUIElement) throws(AccessibilityError) -> Element {
        switch raw {
        case ProcessRequests.system: systemWide
        default:
            switch (raw.process, raw.actualProcess) {
            case (let owner?, let receiver?) where receiver > 0 && receiver != owner: try Element(element: raw, client: self, process: Self.process(receiver), owner: Self.process(owner))
            case (_, let receiver?) where receiver > 0: try Element(element: raw, client: self, process: Self.process(receiver))
            case (let owner?, _): try Element(element: raw, client: self, process: Self.process(owner))
            default: throw .notOpen
            }
        }
    }

    // --- [PROCESSES]

    private static func process(_ pid: pid_t) throws(AccessibilityError) -> ProcessInstance {
        do throws(Errno) { return try ProcessInstance(of: pid) } catch where error == .noSuchProcess { throw .noSuchProcess } catch { throw .system(error) }
    }

    package func worker(for pid: pid_t) throws(AccessibilityError) -> ProcessRequests { try worker(for: Self.process(pid)) }

    package func worker(for process: ProcessInstance?) throws(AccessibilityError) -> ProcessRequests {
        try process?.requireLiving()
        return try lifetime.withLock { held throws(AccessibilityError) in
            switch (held.isClosed, held.registrations[process]) {
            case (true, _): throw .cancelled
            case (false, let registered?): return registered.worker
            case (false, nil):
                let pid = process?.pid ?? 0
                let worker = ProcessRequests(pid: pid, policy: policy, stall: { [stall] () throws(AccessibilityError) in try stall(pid) }, identity: process)
                held.registrations[process] = (worker, process.map { watch($0, worker: worker) })
                return worker
            }
        }
    }

    private func watch(_ process: ProcessInstance, worker: ProcessRequests) -> Task<Void, Never> {
        Task.detached { [weak self] in
            let exit = await Result(catching: process.waitForExit)
            switch exit {
            case .failure(.canceled) where Task.isCancelled: return
            case .failure(let error): worker.shutdown(.system(error))
            case .success: worker.shutdown(.noSuchProcess)
            }
            await worker.finish()
            _ = self?.lifetime.withLock { $0.registrations.removeValue(forKey: process) }
        }
    }

    package func resetCircuit(for process: ProcessInstance) { lifetime.withLock { $0.registrations[process]?.worker }?.resetCircuit() }

    package func forget(_ elements: some Sequence<AXUIElement>, of process: ProcessInstance) { lifetime.withLock { $0.registrations[process]?.worker }?.forget(elements) }

    package func forget(_ elements: some Sequence<AXUIElement>) {
        let removed = Array(elements)
        lifetime.withLock { $0.registrations.values }.forEach { $0.worker.forget(removed) }
    }

    // --- [REQUESTS]

    package func access<Value: Sendable>(
        _ element: AXUIElement, receiving process: ProcessInstance? = nil, priority: Priority = .medium, call: AccessibilityCall = .read, timeout: Duration? = nil,
        _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        let bound = try bind(element)
        switch process {
        case let expected? where bound.process != expected: throw .noSuchProcess
        default: return try await bound.access(priority: priority, call: call, timeout: timeout, operation)
        }
    }

    // --- [BATCHES]

    package func access<Value: Sendable>(
        _ elements: [AXUIElement], priority: Priority = .medium, maxConcurrent: Int? = nil, timeout: Duration? = nil, _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async -> [Result<Value, AccessibilityError>] {
        await Self.ordered(elements, maxConcurrent: maxConcurrent ?? policy.maxConcurrentRequests, key: bind) { element async throws(AccessibilityError) in
            try await element.access(priority: priority, timeout: timeout, operation)
        }
    }

    package func attributes(
        _ names: [NSAccessibility.Attribute], of elements: [AXUIElement], priority: Priority = .medium, maxConcurrent: Int? = nil, timeout: Duration? = nil
    ) async -> [Result<AXUIElement.Attributes, AccessibilityError>] {
        await access(elements, priority: priority, maxConcurrent: maxConcurrent, timeout: timeout) { element throws(AccessibilityError) in
            try element.attributes(names, until: ProcessRequests.deadline).answered()
        }
    }

    public func snapshots(
        _ requests: [(element: Element, request: ElementSnapshotRequest)], priority: Priority = .medium, maxConcurrent: Int? = nil, timeout: Duration? = nil, file: StaticString = #fileID,
        line: UInt = #line
    ) async -> [Result<ElementSnapshot<Element>, AccessibilityError>] {
        let deadline: ContinuousClock.Instant? =
            switch timeout {
            case nil, .zero?: nil
            case let limit?: .now.advanced(by: limit)
            }
        let results = await Self.ordered(
            requests, maxConcurrent: maxConcurrent ?? policy.maxConcurrentRequests,
            key: { pair in SnapshotKey(element: pair.element, request: pair.request, timeout: pair.element.requestTimeout(limitedTo: timeout)) }
        ) { [self] (key: SnapshotKey) async throws(AccessibilityError) in
            try requireOpen()
            let now = ContinuousClock.now
            let allowance =
                switch deadline {
                case let end? where end <= now: throw AccessibilityError.system(.timedOut)
                case let end?: min(key.timeout, now.duration(to: end))
                case nil: key.timeout
                }
            _ = try key.element.handle(in: self)
            return try await worker(for: key.element.process).read(key.element, requesting: key.request, priority: priority, timeout: allowance, startingAt: now)
        }
        let snapshots = zip(requests, results).map { request, outcome in outcome.flatMap { deliver in deliver(request.element) } }
        let delivery = Result(catching: requireOpen)
        return snapshots.map { $0.flatMap { snapshot in delivery.map { snapshot } }.mapError { $0.located(file: file, line: line) } }
    }

    static func ordered<Source, Key: Hashable & Sendable, Value: Sendable>(
        _ subjects: [Source], maxConcurrent: Int, key: (Source) throws(AccessibilityError) -> Key, _ operation: @escaping @Sendable (Key) async throws(AccessibilityError) -> Value
    ) async -> [Result<Value, AccessibilityError>] {
        var unique = OrderedSet<Key>()
        let positions = subjects.map { subject in Result { () throws(AccessibilityError) in try unique.append(key(subject)).index } }
        let outcomes = await unique.concurrentMap(maxConcurrent: max(1, maxConcurrent)) { key in await Result { () async throws(AccessibilityError) in try await operation(key) } }
        return positions.map { $0.flatMap { outcomes[$0] } }
    }

    // --- [SHUTDOWN]

    package func requireOpen() throws(AccessibilityError) {
        try AccessibilityError.checkCancellation()
        switch lifetime.withLock(\.isClosed) {
        case true: throw .cancelled
        case false: break
        }
    }

    public func close() {
        let registrations = lifetime.withLock { held in
            held.isClosed = true
            return held.registrations.values
        }
        let shutdown = registrations.compactMap { $0.worker.beginShutdown(.cancelled) }
        registrations.forEach { $0.exit?.cancel() }
        shutdown.forEach { $0() }
    }

    public func finish() async {
        close()
        _ = await lifetime.withLock { $0.registrations.values }.concurrentMap { worker, exit in
            await worker.finish()
            await exit?.value
        }
        _ = lifetime.withLock { exchange(&$0.registrations, with: [:]) }
    }
}
