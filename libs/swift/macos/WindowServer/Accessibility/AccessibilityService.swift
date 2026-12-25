public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import Dispatch
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct AccessibilityNotification: Sendable {
    public let name: NSAccessibility.Notification
    public let element: AXUIElement
    public let fields: [NSAccessibility.NotificationUserInfoKey: AttributeValue<AXElementHandle>]
    public internal(set) var window: Result<CGWindowID?, WindowServerError> = .success(nil)

    init(name: NSAccessibility.Notification, element: AXUIElement, fields: [NSAccessibility.NotificationUserInfoKey: Any]) {
        (self.name, self.element) = (name, element)
        self.fields = fields.compactMapValues { value in AttributeValue.decode(value as CFTypeRef) }
    }

    public func elements(_ field: NSAccessibility.NotificationUserInfoKey) -> [AXUIElement] { (fields[field]?.elements ?? []).map(\.element) }
}

@MemberwiseInit(.package) public final class AccessibilityService: Sendable {
    public enum Priority: Comparable, CaseIterable, Sendable {
        case low
        case medium
        case high

        private static let queues = (
            low: DispatchConcurrentQueue(label: "WindowServer.accessibility.low", qos: .utility), medium: DispatchConcurrentQueue(label: "WindowServer.accessibility.medium", qos: .userInitiated),
            high: DispatchConcurrentQueue(label: "WindowServer.accessibility.high", qos: .userInteractive)
        )

        var executor: DispatchConcurrentQueue {
            switch self {
            case .low: Self.queues.low
            case .medium: Self.queues.medium
            case .high: Self.queues.high
            }
        }
    }

    @MemberwiseInit(.public) public struct HiddenWindowSearch: Equatable, Sendable {
        public var duration: Duration = .milliseconds(150)
        public var limit: Int = 3_000
        public var rest: Duration = .seconds(5)
    }

    @MemberwiseInit(.public) public struct Policy: Equatable, Sendable {
        public var messagingTimeout: Duration = .seconds(1)
        public var unresponsiveStallThreshold: Duration = .seconds(1)
        public var circuitBreakerFailureThreshold: Int = 3
        public var circuitBreakerCooldown: Duration = .seconds(5)
        public var maxConcurrentRequests: Int = min(max(4, ProcessInfo.processInfo.activeProcessorCount), 8)
        public var windowCacheCapacity: Int = 256
        public var factsCapacity: Int = 16_384
        public var menuSearchDepth: Int = 4
        public var hiddenWindowSearch: HiddenWindowSearch = HiddenWindowSearch()
    }

    private struct Worker: Sendable {
        let worker: ProcessAXWorker
        let identity: ProcessInstance
        let watch: Task<Void, Never>

        func retire() {
            watch.cancel()
            worker.shutdown()
        }
    }

    @Init(.package) private let connectionID: Int32
    public let policy: Policy
    private let workers = Mutex<[pid_t: Worker]?>([:])

    public convenience init(connection: ServerConnection, policy: Policy = Policy()) { self.init(connectionID: connection.sharedConnectionID, policy: policy) }

    deinit { shutdown() }

    // --- [WORKERS]

    package func worker(for pid: pid_t) throws(WindowServerError) -> ProcessAXWorker {
        let (held, retired) = try workers.withLock { table throws(WindowServerError) -> (Worker, Worker?) in
            switch (table, table?[pid]) {
            case (nil, _): throw .cancelled
            case (.some, let current?) where !current.identity.hasExited: return (current, nil)
            case (.some, let stale):
                let identity = try WindowServerError.catching(ProcessInstance(of: pid)) { (_: Errno) in .noSuchProcess }
                let fresh = Worker(worker: ProcessAXWorker(pid: pid, connectionID: connectionID, policy: policy, identity: identity), identity: identity, watch: watch(identity))
                table?[pid] = fresh
                return (fresh, stale)
            }
        }
        retired?.retire()
        return held.worker
    }

    private func worker(of element: AXUIElement) throws(WindowServerError) -> ProcessAXWorker {
        switch element.process {
        case let pid?: try worker(for: pid)
        case nil: throw WindowServerError.notOpen
        }
    }

    private func watch(_ identity: ProcessInstance) -> Task<Void, Never> {
        Task { [weak self] in
            let hasExited = await Result(catching: identity.waitForExit)[case: \.success] != nil || identity.hasExited
            let retired = self?.workers.withLock { table in hasExited && table?[identity.pid]?.identity == identity ? table?.removeValue(forKey: identity.pid) : nil }
            retired?.retire()
        }
    }

    public func resetCircuit(for pid: pid_t) { workers.withLock { table in table?[pid]?.worker }?.resetCircuit() }

    public func forget(_ elements: some Sequence<AXUIElement>, of pid: pid_t) { workers.withLock { table in table?[pid]?.worker }?.forget(elements) }

    public func retire(_ pid: pid_t) { workers.withLock { table in table?.removeValue(forKey: pid) }?.retire() }

    public func shutdown() { workers.withLock { table in table.take() }?.values.forEach { held in held.retire() } }

    // --- [ACCESS]

    public func access<Value: Sendable>(
        _ element: AXUIElement, priority: Priority = .medium, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value { try await worker(of: element).access(element, priority: priority, operation) }

    public func access<Value: Sendable>(
        _ elements: [AXUIElement], priority: Priority = .medium, maxConcurrent: Int? = nil, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async -> [Result<Value, WindowServerError>] { await fanOut(elements) { worker, group in await worker.access(group, priority: priority, maxConcurrent: maxConcurrent, operation) } }

    private func fanOut<Value: Sendable>(
        _ elements: [AXUIElement], reading: @escaping @Sendable (ProcessAXWorker, [AXUIElement]) async -> [Result<Value, WindowServerError>]
    ) async -> [Result<Value, WindowServerError>] {
        let grouped = Dictionary(grouping: OrderedSet(elements).map(AXElementHandle.init)) { handle in handle.element.process }
        let cohorts: [[(AXElementHandle, Result<Value, WindowServerError>)]] = await grouped.concurrentMap(maxConcurrent: max(1, grouped.count)) { [self] entry in
            let reads: [Result<Value, WindowServerError>] =
                switch Result(catching: { () throws(WindowServerError) in try worker(of: entry.value[0].element) }) {
                case .success(let worker): await reading(worker, entry.value.map(\.element))
                case .failure(let error): entry.value.map { _ in .failure(error) }
                }
            return Array(zip(entry.value, reads))
        }
        let settled = Dictionary(cohorts.joined().map { handle, read in (handle.element, read) }) { first, _ in first }
        return elements.compactMap { element in settled[element] }
    }

    // --- [READS]

    public func attributes(
        _ names: [NSAccessibility.Attribute], of elements: [AXUIElement], priority: Priority = .medium, maxConcurrent: Int? = nil
    ) async -> [Result<AXUIElement.Attributes, WindowServerError>] {
        await fanOut(elements) { worker, group in await worker.attributes(names, of: group, priority: priority, maxConcurrent: maxConcurrent) }
    }

    public func read(
        _ elements: [AXUIElement], requesting request: @escaping @Sendable (AXUIElement) -> AXUIElement.Request = { _ in .standard }, priority: Priority = .medium, maxConcurrent: Int? = nil
    ) async -> [Result<AXUIElement.Read, WindowServerError>] {
        await fanOut(elements) { worker, group in await worker.read(group, requesting: request, priority: priority, maxConcurrent: maxConcurrent) }
    }

    public func statusItems(priority: Priority = .medium) async -> [pid_t: Result<[AXUIElement], WindowServerError>] {
        let read: [(pid_t, Result<[AXElementHandle], WindowServerError>)] = await ServerConnection.statusItemHosts.concurrentMap { [self] entry in
            let (host, bars) = (entry.key, entry.value)
            let items = await Result { () async throws(WindowServerError) -> [AXElementHandle] in
                let worker = try worker(for: host)
                return try await worker.perform(priority: priority) { () throws(WindowServerError) -> [AXElementHandle] in
                    let windows = try worker.application.windows().filter { window in window.drawingWindowID.map(bars.contains) == true }
                    return try worker.visit(windows) { window throws(WindowServerError) in try window.elements(.children) }.joined().map(AXElementHandle.init)
                }
            }
            return (host, items)
        }
        return Dictionary(uniqueKeysWithValues: read.map { host, items in (host, items.map { handles in handles.map(\.element) }) })
    }

    // --- [WRITES]

    public func perform(_ action: NSAccessibility.Action, on element: AXUIElement, priority: Priority = .high) async throws(WindowServerError) {
        try await access(element, priority: priority) { element throws(WindowServerError) in try element.perform(action) }
    }

    public func set(_ attribute: NSAccessibility.Attribute, to value: AttributeValue<AXElementHandle>, on element: AXUIElement, priority: Priority = .high) async throws(WindowServerError) {
        try await access(element, priority: priority) { element throws(WindowServerError) in try element.set(attribute, to: value) }
    }

    // --- [NOTIFICATIONS]

    public func notifications(
        of pid: pid_t, for events: [NSAccessibility.Notification], on element: AXUIElement? = nil
    ) async throws(WindowServerError) -> some AsyncSequence<AccessibilityNotification, Never> & Sendable { try await worker(for: pid).notifications(for: events, on: element) }
}
