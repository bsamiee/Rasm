package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
internal import Containers
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Dispatch
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import OrderedCollections
package import Processes
internal import Synchronization
internal import System
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

package enum SystemWindowAction: Sendable {
    case enterFullScreen, minimize, minimizeAll, close, zoom
    case fill, center, returnToPreviousSize
    case leftHalf, rightHalf, topHalf, bottomHalf
    case topLeftQuarter, topRightQuarter, bottomLeftQuarter, bottomRightQuarter

    fileprivate enum Direct {
        case attribute(NSAccessibility.Attribute)
        case button(NSAccessibility.Attribute)

        func perform(on element: AXUIElement) -> AXError {
            switch self {
            case .attribute(let attribute): element.writeAttribute(attribute, value: true as NSNumber)
            case .button(let button): element.press(button)
            }
        }
    }

    fileprivate var route: (direct: Direct?, selector: Selector) {
        switch self {
        case .enterFullScreen: (.attribute(.fullScreen), #selector(NSWindow.toggleFullScreen(_:)))
        case .minimize: (.attribute(.minimized), #selector(NSWindow.performMiniaturize(_:)))
        case .close: (.button(.closeButton), #selector(NSWindow.performClose(_:)))
        case .zoom: (.button(.zoomButton), #selector(NSWindow.performZoom(_:)))
        case .minimizeAll: (nil, #selector(NSApplication.miniaturizeAll(_:)))
        case .fill: (nil, #selector(NSWindow._zoomFill(_:)))
        case .center: (nil, #selector(NSWindow._zoomCenter(_:)))
        case .leftHalf: (nil, #selector(NSWindow._zoomLeft(_:)))
        case .rightHalf: (nil, #selector(NSWindow._zoomRight(_:)))
        case .topHalf: (nil, #selector(NSWindow._zoomTop(_:)))
        case .bottomHalf: (nil, #selector(NSWindow._zoomBottom(_:)))
        case .topLeftQuarter: (nil, #selector(NSWindow._zoomTopLeft(_:)))
        case .topRightQuarter: (nil, #selector(NSWindow._zoomTopRight(_:)))
        case .bottomLeftQuarter: (nil, #selector(NSWindow._zoomBottomLeft(_:)))
        case .bottomRightQuarter: (nil, #selector(NSWindow._zoomBottomRight(_:)))
        case .returnToPreviousSize: (nil, #selector(NSWindow._zoomUndo(_:)))
        }
    }
}

package enum AXCallPriority: Comparable, CaseIterable, Sendable {
    case low
    case medium
    case high

    fileprivate var queue: DispatchQueue {
        switch self {
        case .high: .global(qos: .userInteractive)
        case .medium: .global(qos: .userInitiated)
        case .low: .global(qos: .utility)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

package struct AXNotification: Sendable {
    package let name: NSAccessibility.Notification
    package let window: Result<CGWindowID?, WindowServerError>
}

package struct AXWorkerPolicy: Equatable, Sendable {
    // --- [PROPERTIES]

    package let messagingTimeout: Duration
    package let unresponsiveStallThreshold: Duration
    package let circuitBreakerFailureThreshold: Int
    package let circuitBreakerCooldown: Duration
    package let windowCacheCapacity: Int
    package let menuSearchMaxDepth: Int
    package let maxConcurrentRequests: Int
    package let factsCapacity: Int

    package static let `default` = Self()

    // --- [INITIALIZATION]

    package init(
        messagingTimeout: Duration = .seconds(1), unresponsiveStallThreshold: Duration = .seconds(1), circuitBreakerFailureThreshold: Int = 3, circuitBreakerCooldown: Duration = .seconds(5),
        windowCacheCapacity: Int = 256, menuSearchMaxDepth: Int = 4, maxConcurrentRequests: Int = min(max(4, ProcessInfo.processInfo.activeProcessorCount), 8), factsCapacity: Int = 16_384
    ) {
        (self.messagingTimeout, self.unresponsiveStallThreshold, self.circuitBreakerCooldown) = (messagingTimeout, unresponsiveStallThreshold, circuitBreakerCooldown)
        (self.circuitBreakerFailureThreshold, self.windowCacheCapacity, self.menuSearchMaxDepth) = (max(1, circuitBreakerFailureThreshold), max(1, windowCacheCapacity), max(1, menuSearchMaxDepth))
        (self.maxConcurrentRequests, self.factsCapacity) = (max(1, maxConcurrentRequests), max(1, factsCapacity))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class ProcessAXWorker: Sendable {
    // --- [TYPES]

    private enum Circuit: Sendable {
        enum Observation: Sendable {
            case answered
            case failed(Int)
            case ignored

            func combined(with other: Self) -> Self {
                switch (self, other) {
                case (.answered, _), (_, .answered): .answered
                case (.failed(let left), .failed(let right)): .failed(left + right)
                case (.ignored, _): other
                case (_, .ignored): self
                }
            }
        }

        case closed(failures: Int)
        case open(until: ContinuousClock.Instant)

        func tripped(_ threshold: Int, by count: Int, until deadline: ContinuousClock.Instant) -> Self {
            let failures =
                switch self {
                case .closed(let failures): failures + count
                case .open: count
                }
            return failures >= threshold ? .open(until: deadline) : .closed(failures: failures)
        }
    }

    private struct Queued: Sendable {
        let id: UUID
        let priority: AXCallPriority
        let run: @Sendable () -> Void
    }

    private struct Live: Sendable {
        var active = 0
        var waiters: [Queued] = []
        var inFlight: [UUID: @Sendable () -> Void] = [:]
        var observers: [UUID: @Sendable () -> Void] = [:]
        var facts: BoundedCache<AXUIElement, AXElementFacts>

        mutating func enqueue(_ item: Queued, cancel: @escaping @Sendable () -> Void, limit: Int) -> (@Sendable () -> Void)? {
            inFlight[item.id] = cancel
            let available = active < limit
            active += available ? 1 : 0
            _ = (available ? nil : item).map { held in
                let index = waiters.firstIndex { queued in held.priority > queued.priority } ?? waiters.endIndex
                waiters.insert(held, at: index)
            }
            return available ? item.run : nil
        }

        mutating func release() -> (@Sendable () -> Void)? {
            switch waiters.isEmpty {
            case true:
                active = max(0, active - 1)
                return nil
            case false: return waiters.removeFirst().run
            }
        }

        mutating func removeQueued(_ id: UUID) {
            switch waiters.firstIndex(where: { queued in queued.id == id }) {
            case let index?:
                _ = waiters.remove(at: index)
                _ = inFlight.removeValue(forKey: id)
            case nil: ()
            }
        }
    }

    private struct State: Sendable {
        var live: Live?
        var circuit = Circuit.closed(failures: 0)

        mutating func observe(_ id: UUID, until finish: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
            live?.observers[id] = finish
            return live == nil ? finish : nil
        }
    }

    // --- [STATE]

    @TaskLocal private static var entered: Set<ObjectIdentifier> = []

    private let pid: pid_t
    private let own: Bool
    private let policy: AXWorkerPolicy
    private let identity: ProcessInstance?
    private let currentInstant: @Sendable () -> ContinuousClock.Instant
    private let stall: @Sendable () -> Result<Duration?, WindowServerError>
    private let startObserver: (@Sendable (pid_t, [NSAccessibility.Notification], @escaping @Sendable (AXNotification) -> Void) throws(WindowServerError) -> @Sendable () -> Void)?
    private let windows: AXWindowIdentityCache
    private let state: Mutex<State>

    private var cancellation: WindowServerError { WindowServerError(.cancelled) }

    // --- [INITIALIZATION]

    package init(
        pid: pid_t, connectionID: Int32, policy: AXWorkerPolicy = .default, responsivenessProbe: (@Sendable (pid_t, Int32) throws(WindowServerError) -> Duration?)? = nil,
        startObserver: (@Sendable (pid_t, [NSAccessibility.Notification], @escaping @Sendable (AXNotification) -> Void) throws(WindowServerError) -> @Sendable () -> Void)? = nil,
        currentInstant: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, identity: ProcessInstance? = nil
    ) {
        let own = pid == getpid()
        let serial = Mutex<ProcessSerial?>(nil)
        (self.pid, self.own, self.policy, self.identity, self.currentInstant, self.startObserver) = (pid, own, policy, identity, currentInstant, startObserver)
        stall =
            switch (own, responsivenessProbe) {
            case (true, _): { .success(nil) }
            case (false, let probe?): { Result { () throws(WindowServerError) in try probe(pid, connectionID) } }
            case (false, nil):
                {
                    let found = serial.withLock { held in
                        held = held ?? ProcessSerial.of(pid)
                        return held
                    }
                    return Result { () throws(WindowServerError) in try found?.pendingEventAge(connectionID: connectionID) }.map { age in age.flatMap(\.self) }
                }
            }
        windows = AXWindowIdentityCache(pid: pid, policy: policy)
        state = Mutex(State(live: Live(facts: BoundedCache(capacity: policy.factsCapacity))))
    }

    deinit { shutdown() }

    // --- [LIFECYCLE]

    package func shutdown() {
        let ended = state.withLock { held in held.live.take() }
        ended?.inFlight.values.forEach { cancel in cancel() }
        ended?.observers.values.forEach { finish in finish() }
        windows.invalidate()
    }

    package func resetCircuit() { state.withLock { held in held.circuit = .closed(failures: 0) } }

    // --- [SCHEDULING]

    package func perform<Value: Sendable>(priority: AXCallPriority = .medium, operation: @escaping @Sendable () throws(WindowServerError) -> Value) async throws(WindowServerError) -> Value {
        try await schedule(priority: priority) { self.execute(operation) }.get()
    }

    fileprivate func performSync<Value: Sendable>(_ operation: @escaping @Sendable () throws(WindowServerError) -> Value) -> Result<Value, WindowServerError> {
        switch (Self.entered.contains(ObjectIdentifier(self)), own, Task.isCancelled) {
        case (true, _, _): Result(catching: operation)
        case (false, _, true): .failure(cancellation)
        case (false, true, false): CFRunLoopGetMain().run { self.execute(operation) }
        case (false, false, false): execute(operation)
        }
    }

    package func access<Value: Sendable>(
        _ element: AXUIElement, priority: AXCallPriority = .medium, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value { try await perform(priority: priority) { () throws(WindowServerError) in try operation(self.timed(element)) } }

    package func accessBatch<Value: Sendable>(
        of elements: [AXUIElement], priority: AXCallPriority = .medium, maxConcurrent: Int? = nil, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async -> [Result<Value, WindowServerError>] {
        await performBatch(of: elements.map(AXElementHandle.init), priority: priority, maxConcurrent: maxConcurrent) { [self] handle throws(WindowServerError) in try operation(timed(handle.element)) }
    }

    package func readAttributes(
        of elements: [AXUIElement], attributes requested: [NSAccessibility.Attribute], priority: AXCallPriority = .medium, maxConcurrent: Int? = nil
    ) async -> [Result<AXAttributeBatch, WindowServerError>] {
        await accessBatch(of: elements, priority: priority, maxConcurrent: maxConcurrent) { [pid] element throws(WindowServerError) in
            let batch = element.attributeBatch(requested)
            return switch batch.answer {
            case .success: batch
            case let refused: throw WindowServerError(refused, process: pid)
            }
        }
    }

    package func readElements(
        of elements: [AXUIElement], requesting request: @escaping @Sendable (AXUIElement) -> AXElementRequest = { _ in .standard }, priority: AXCallPriority = .medium, maxConcurrent: Int? = nil
    ) async -> [Result<AXElementRead, WindowServerError>] {
        await accessBatch(of: elements, priority: priority, maxConcurrent: maxConcurrent) { [self] element throws(WindowServerError) in try decodeElement(element, requesting: request(element)) }
    }

    package func forget(_ elements: some Sequence<AXUIElement>) { state.withLock { held in elements.forEach { element in held.live?.facts[element] = nil } } }

    package func notifications(for events: [NSAccessibility.Notification]) async throws(WindowServerError) -> AsyncStream<AXNotification> {
        let (stream, continuation) = AsyncStream.makeStream(of: AXNotification.self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { held in held.live?.observers.removeValue(forKey: id) }?() }
        try await perform { [self] () throws(WindowServerError) in
            let stop: @Sendable () -> Void =
                switch startObserver {
                case let start?: try start(pid, events) { notice in continuation.yield(notice) }
                case nil: try relay(events, into: continuation)
                }
            let finish: @Sendable () -> Void = {
                stop()
                continuation.finish()
            }
            state.withLock { held in held.observe(id, until: finish) }?()
        }
        return stream
    }

    private func relay(_ events: [NSAccessibility.Notification], into continuation: AsyncStream<AXNotification>.Continuation) throws(WindowServerError) -> @Sendable () -> Void {
        let (raw, rawContinuation) = AsyncStream.makeStream(of: (handle: AXElementHandle, notification: NSAccessibility.Notification).self)
        let detach = try AXObserverSession(pid: pid) { element, notification, _ in rawContinuation.yield((AXElementHandle(element), notification)) }.register(events)
        let relay = Task { [weak self, windows] in
            await raw.forEach { entry in
                let element = entry.handle.element
                let window: Result<CGWindowID?, WindowServerError> =
                    switch (entry.notification, windows.id(of: element)) {
                    case (.uiElementDestroyed, _): .success(windows.remove(element))
                    case (_, let cached?): .success(cached)
                    case (let name, nil):
                        await Result { () async throws(WindowServerError) -> CGWindowID? in
                            switch self {
                            case let worker?:
                                try await worker.access(element) { target throws(WindowServerError) -> CGWindowID? in
                                    try target.drawingWindowID.map { id throws(WindowServerError) -> CGWindowID in
                                        switch name {
                                        case .windowCreated: try windows.store(target, for: id)
                                        default: id
                                        }
                                    }
                                }
                            case nil: throw WindowServerError(.cancelled)
                            }
                        }
                    }
                continuation.yield(AXNotification(name: entry.notification, window: window))
            }
        }
        return {
            detach()
            rawContinuation.finish()
            relay.cancel()
        }
    }

    // --- [EXECUTION]

    private func schedule<Value: Sendable>(priority: AXCallPriority, _ work: @escaping @Sendable () -> Result<Value, WindowServerError>) async -> Result<Value, WindowServerError> {
        switch own {
        case true: await MainActor.run(body: work)
        case false: await dispatch(priority: priority, work)
        }
    }

    package func performBatch<Key: Hashable & Sendable, Value: Sendable>(
        of subjects: [Key], priority: AXCallPriority = .medium, maxConcurrent: Int? = nil, _ operation: @escaping @Sendable (Key) throws(WindowServerError) -> Value
    ) async -> [Result<Value, WindowServerError>] {
        let gate: WindowServerError?? = subjects.isEmpty ? nil : .some(preflight())
        switch gate {
        case nil: return []
        case let refusal??:
            recordCircuit(observeCircuitFailure(refusal, elapsed: .zero))
            return subjects.map { _ in .failure(refusal) }
        case .some(nil):
            let unique = OrderedSet(subjects)
            let failures = Atomic<Int>(0)
            let settled: [(outcome: Result<Value, WindowServerError>, observation: Circuit.Observation)] = await unique.concurrentMap(
                maxConcurrent: max(1, maxConcurrent ?? policy.maxConcurrentRequests)
            ) { [self] subject in
                let scheduled = await schedule(priority: priority) { [self] () -> Result<(outcome: Result<Value, WindowServerError>, observation: Circuit.Observation), WindowServerError> in
                    switch failures.load(ordering: .relaxed) {
                    case policy.circuitBreakerFailureThreshold...: return .success((.failure(WindowServerError(.unresponsive(stall: .zero))), .ignored))
                    default:
                        let started = currentInstant()
                        let outcome = Result(catching: { () throws(WindowServerError) in try operation(subject) })
                        let observation = observeCircuit(outcome, elapsed: started.duration(to: currentInstant()))
                        switch observation {
                        case .failed(let count): failures.add(count, ordering: .relaxed)
                        case .answered, .ignored: ()
                        }
                        return .success((outcome, observation))
                    }
                }
                return switch scheduled {
                case .success(let entry): entry
                case .failure(let error): (.failure(error), .ignored)
                }
            }
            recordCircuit(settled.reduce(Circuit.Observation.ignored) { observation, entry in observation.combined(with: entry.observation) })
            let outcomes = Dictionary(zip(unique, settled.map(\.outcome))) { first, _ in first }
            return subjects.compactMap { subject in outcomes[subject] }
        }
    }

    private func dispatch<Value: Sendable>(priority: AXCallPriority, _ work: @escaping @Sendable () -> Result<Value, WindowServerError>) async -> Result<Value, WindowServerError> {
        let id = UUID()
        let slot = ContinuationSlot<Result<Value, WindowServerError>, Never>()
        let cancel: @Sendable () -> Void = { [cancellation] in slot.resolve(.success(.failure(cancellation))) }
        let run: @Sendable () -> Void = { [weak self, priority] in
            priority.queue.async { [weak self] in
                let outcome = slot.isWaiting ? work() : nil
                let next = self?.state.withLock { held -> (@Sendable () -> Void)? in
                    _ = held.live?.inFlight.removeValue(forKey: id)
                    return held.live?.release()
                }
                next?()
                switch outcome {
                case let outcome?: slot.resolve(.success(outcome))
                case nil: ()
                }
            }
        }
        let outcome = await withTaskCancellationHandler {
            await slot.wait {
                let admission: (admitted: Bool, start: (@Sendable () -> Void)?) = state.withLock { held in
                    switch held.live {
                    case nil: (false, nil)
                    case .some: (true, held.live?.enqueue(Queued(id: id, priority: priority, run: run), cancel: cancel, limit: policy.maxConcurrentRequests))
                    }
                }
                switch admission {
                case (false, _): cancel()
                case (true, let start?): start()
                case (true, nil): ()
                }
            }
        } onCancel: {
            state.withLock { held in held.live?.removeQueued(id) }
            cancel()
        }
        state.withLock { held in
            held.live?.removeQueued(id)
            _ = held.live?.inFlight.removeValue(forKey: id)
        }
        return outcome
    }

    private func preflight() -> WindowServerError? {
        let now = currentInstant()
        let (running, circuit) = state.withLock { held in (held.live != nil, held.circuit) }
        return switch (Task.isCancelled || !running, identity?.hasExited == true, circuit) {
        case (true, _, _): cancellation
        case (false, true, _): WindowServerError(.noSuchProcess)
        case (false, false, .open(let until)) where now < until: WindowServerError(.circuitOpen(retryAfter: now.duration(to: until)))
        case (false, false, .open), (false, false, .closed):
            switch stall() {
            case .success(let age?) where age >= policy.unresponsiveStallThreshold: WindowServerError(.unresponsive(stall: age))
            case .success: nil
            case .failure(let error): error
            }
        }
    }

    private var stalled: Bool {
        switch stall() {
        case .success(let age?): age >= policy.unresponsiveStallThreshold
        case .success(nil), .failure: false
        }
    }

    private func observeCircuitFailure(_ error: WindowServerError, elapsed: Duration) -> Circuit.Observation {
        switch error.reason {
        case .unresponsive: .failed(1)
        case .unanswered, .unansweredMayHaveRun: elapsed >= policy.messagingTimeout / 2 || stalled ? .failed(1) : .ignored
        case .privacy, .accessibility, .windowServer, .system, .foundation, .rendering, .absent, .invalidValue, .notOpen, .refused, .readBack, .attempts, .noSuchProcess, .circuitOpen, .noBackingStore,
            .cancelled:
            .ignored
        }
    }

    private func observeCircuit<Value>(_ outcome: Result<Value, WindowServerError>, elapsed: Duration) -> Circuit.Observation {
        switch outcome {
        case .success: .answered
        case .failure(let error): observeCircuitFailure(error, elapsed: elapsed)
        }
    }

    private func recordCircuit(_ observation: Circuit.Observation) {
        switch observation {
        case .answered: resetCircuit()
        case .failed(let count):
            let deadline = currentInstant().advanced(by: policy.circuitBreakerCooldown)
            state.withLock { held in held.circuit = held.circuit.tripped(policy.circuitBreakerFailureThreshold, by: count, until: deadline) }
        case .ignored: ()
        }
    }

    private func execute<Value: Sendable>(_ operation: () throws(WindowServerError) -> Value) -> Result<Value, WindowServerError> {
        let started = currentInstant()
        let outcome = preflight().map(Result<Value, WindowServerError>.failure) ?? Self.$entered.withValue(Self.entered.union([ObjectIdentifier(self)])) { Result(catching: operation) }
        recordCircuit(observeCircuit(outcome, elapsed: started.duration(to: currentInstant())))
        return outcome
    }

    // --- [ACCESSIBILITY]

    package var application: AXUIElement { timed(AXUIElementCreateApplication(pid)) }

    package func timed(_ element: AXUIElement) -> AXUIElement {
        _ = AXUIElementSetMessagingTimeout(element, Float(policy.messagingTimeout / .seconds(1)))
        return element
    }

    package func bounded(_ element: AXUIElement, within allowance: Duration) -> AXError { AXUIElementSetMessagingTimeout(element, Float(min(allowance, policy.messagingTimeout) / .seconds(1))) }

    private func decodeElement(_ element: AXUIElement, requesting request: AXElementRequest) throws(WindowServerError) -> AXElementRead {
        let known = state.withLock { held in held.live?.facts.touch(element) }
        let read = element.snapshot(requesting: request, known: known)
        switch read.facts {
        case let facts?: state.withLock { held in held.live?.facts[element] = facts }
        case nil: ()
        }
        return switch read.answer {
        case .success: AXElementRead(element: read.element, handles: read.handles)
        case let refused: throw WindowServerError(refused, process: pid)
        }
    }

    fileprivate func window(_ id: CGWindowID) throws(WindowServerError) -> AXUIElement? {
        switch windows.element(for: id) {
        case let cached?: cached
        case nil:
            switch application.elements(.windows) {
            case (.success, let listed):
                try (listed ?? []).first { element in timed(element).drawingWindowID == id }.map { (element: AXUIElement) throws(WindowServerError) -> AXUIElement in
                    try windows.store(element, for: id)
                    return element
                }
            case (let refused, _): throw WindowServerError(refused, process: pid)
            }
        }
    }

    fileprivate func menuItem(_ selector: Selector) throws(WindowServerError) -> AXUIElement {
        let identifier = NSStringFromSelector(selector)
        let bar = application.rawAttribute(.menuBar).value.flatMap(AXUIElement.decode)
        let item = bar.flatMap { (bar: AXUIElement) -> AXUIElement? in
            let levels = sequence(first: (frontier: [bar], seen: Set([bar]), match: AXUIElement?.none)) { level in
                let scanned: [(element: AXUIElement, matched: Bool, children: [AXUIElement])] = level.frontier.map { node in
                    let batch = self.timed(node).attributeBatch([.identifier, .children])
                    return (node, batch.values[.identifier]?.text == identifier, (batch.values[.children]?.elements ?? []).map { id in batch.handles[id.rawValue] })
                }
                let matched = scanned.first(where: \.matched)?.element
                let next = matched == nil ? scanned.flatMap(\.children).filter { child in !level.seen.contains(child) } : []
                return switch (level.match, matched, next.isEmpty) {
                case (.some, _, _), (nil, nil, true): nil
                case (nil, let hit?, _): (frontier: [], seen: level.seen, match: hit)
                case (nil, nil, false): (frontier: next, seen: level.seen.union(next), match: nil)
                }
            }
            return levels.prefix(policy.menuSearchMaxDepth + 2).lazy.compactMap(\.match).first
        }
        return switch item {
        case let item?: item
        case nil: throw .init(.absent)
        }
    }

    fileprivate func failure(_ status: AXError, window: CGWindowID, call: AccessibilityCall = .read) -> WindowServerError {
        switch status {
        case .invalidUIElement: windows.remove(window)
        default: ()
        }
        return WindowServerError(status, process: pid, call: call)
    }

    fileprivate func check(_ status: AXError, window: CGWindowID, call: AccessibilityCall = .read) throws(WindowServerError) {
        switch status {
        case .success: ()
        case let failed: throw failure(failed, window: window, call: call)
        }
    }
}

package final class ProcessAXWorkerPool: Sendable {
    // --- [STATE]

    private struct Worker: Sendable {
        let worker: ProcessAXWorker
        let identity: ProcessInstance
        let watch: Task<Void, Never>

        func retire() {
            watch.cancel()
            worker.shutdown()
        }
    }

    private let connectionID: Int32
    package let policy: AXWorkerPolicy
    private let workers = Mutex<[pid_t: Worker]?>([:])

    // --- [INITIALIZATION]

    package init(connectionID: Int32, policy: AXWorkerPolicy = .default) { (self.connectionID, self.policy) = (connectionID, policy) }

    deinit { shutdown() }

    // --- [OPERATIONS]

    package func shutdown() { workers.withLock { table in table.take() }?.values.forEach { held in held.retire() } }

    package func resetCircuit(for pid: pid_t) { workers.withLock { table in table?[pid]?.worker }?.resetCircuit() }

    package func forget(_ elements: some Sequence<AXUIElement>, of pid: pid_t) { workers.withLock { table in table?[pid]?.worker }?.forget(elements) }

    package func worker(for pid: pid_t) throws(WindowServerError) -> ProcessAXWorker {
        let (held, retired) = try workers.withLock { table throws(WindowServerError) -> (Worker, Worker?) in
            switch (table, table?[pid]) {
            case (nil, _): throw .init(.cancelled)
            case (.some, let current?) where !current.identity.hasExited: return (current, nil)
            case (.some, let stale):
                let identity = try WindowServerError.catching(as: { _ in .noSuchProcess }, { try ProcessInstance(of: pid) })
                let fresh = Worker(worker: ProcessAXWorker(pid: pid, connectionID: connectionID, policy: policy, identity: identity), identity: identity, watch: watch(identity))
                table?[pid] = fresh
                return (fresh, stale)
            }
        }
        retired?.retire()
        return held.worker
    }

    package func accessBatch<Value: Sendable>(
        of elements: [AXUIElement], priority: AXCallPriority = .medium, maxConcurrent: Int? = nil, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async -> [Result<Value, WindowServerError>] { await fanOut(elements) { worker, group in await worker.accessBatch(of: group, priority: priority, maxConcurrent: maxConcurrent, operation) } }

    package func readElements(
        _ elements: [AXUIElement], requesting request: @escaping @Sendable (AXUIElement) -> AXElementRequest = { _ in .standard }, priority: AXCallPriority = .medium, maxConcurrent: Int? = nil
    ) async -> [Result<AXElementRead, WindowServerError>] {
        await fanOut(elements) { worker, group in await worker.readElements(of: group, requesting: request, priority: priority, maxConcurrent: maxConcurrent) }
    }

    package func readAttributes(
        of elements: [AXUIElement], attributes requested: [NSAccessibility.Attribute], priority: AXCallPriority = .medium, maxConcurrent: Int? = nil
    ) async -> [Result<AXAttributeBatch, WindowServerError>] {
        await fanOut(elements) { worker, group in await worker.readAttributes(of: group, attributes: requested, priority: priority, maxConcurrent: maxConcurrent) }
    }

    package func statusItems(priority: AXCallPriority = .medium) async -> [pid_t: Result<[AXElementHandle], WindowServerError>] {
        let hosts = ServerConnection.statusItemHosts
        let read: [(pid_t, Result<[AXElementHandle], WindowServerError>)] = await hosts.concurrentMap { [self] entry in
            let (host, bars) = (entry.key, entry.value)
            let items = await Result { () async throws(WindowServerError) -> [AXElementHandle] in
                let worker = try worker(for: host)
                return try await worker.perform(priority: priority) { () throws(WindowServerError) -> [AXElementHandle] in
                    let listed = worker.application.elements(.windows)
                    let windows = try listed.answer.answered(listed.elements, process: host) ?? []
                    let items = try windows.filter { window in window.drawingWindowID.map(bars.contains) == true }.map { window throws(WindowServerError) -> [AXUIElement] in
                        let children = worker.timed(window).elements(.children)
                        return try children.answer.answered(children.elements, process: host) ?? []
                    }
                    return items.joined().map(AXElementHandle.init)
                }
            }
            return (host, items)
        }
        return Dictionary(read) { first, _ in first }
    }

    private func fanOut<Value: Sendable>(
        _ elements: [AXUIElement], reading: @escaping @Sendable (ProcessAXWorker, [AXUIElement]) async -> [Result<Value, WindowServerError>]
    ) async -> [Result<Value, WindowServerError>] {
        let grouped = Dictionary(grouping: OrderedSet(elements).map(AXElementHandle.init)) { handle in handle.element.process }
        let cohorts: [[(AXElementHandle, Result<Value, WindowServerError>)]] = await grouped.concurrentMap(maxConcurrent: max(1, grouped.count)) { [self] entry in
            let reads: [Result<Value, WindowServerError>] =
                switch entry.key.map({ pid in Result { () throws(WindowServerError) in try worker(for: pid) } }) {
                case .success(let worker)?: await reading(worker, entry.value.map(\.element))
                case .failure(let error)?: entry.value.map { _ in .failure(error) }
                case nil: entry.value.map { _ in .failure(WindowServerError(.notOpen)) }
                }
            return Array(zip(entry.value, reads))
        }
        let settled = Dictionary(cohorts.joined().map { handle, read in (handle.element, read) }) { first, _ in first }
        return elements.compactMap { element in settled[element] }
    }

    private func watch(_ identity: ProcessInstance) -> Task<Void, Never> {
        Task { [weak self] in
            let exited = await identity.exits().first { outcome in outcome.is(\.success) || identity.hasExited }
            let retired = exited.flatMap { _ in
                self?.workers.withLock { table in
                    table.flatMap { current in current[identity.pid] }.flatMap { held in held.identity == identity ? held : nil }.flatMap { _ in table?.removeValue(forKey: identity.pid) }
                }
            }
            retired?.retire()
        }
    }
}

package struct AXWindowAccess: Sendable {
    // --- [CALLS]

    package let frame: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> CGRect?
    package let role: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> NSAccessibility.Role?
    package let isSettable: @Sendable (NSAccessibility.Attribute, CGWindowID, pid_t) throws(WindowServerError) -> Bool
    package let writeFrameAttribute: @Sendable (NSAccessibility.Attribute, AttributeValue.Scalar, CGWindowID, pid_t) throws(WindowServerError) -> Void
    package let enhancedUserInterface: @Sendable (pid_t) throws(WindowServerError) -> Bool
    package let setEnhancedUserInterface: @Sendable (Bool, pid_t) throws(WindowServerError) -> Void
    package let performRaise: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> Void
    package let performSystemMenuAction: @Sendable (SystemWindowAction, CGWindowID, pid_t) throws(WindowServerError) -> Void
    var workers: (@Sendable (pid_t) throws(WindowServerError) -> ProcessAXWorker)?

    // --- [FACTORIES]

    package static func live(in pool: ProcessAXWorkerPool) -> Self { hosted(by: pool.worker(for:), target: nil) }

    package static func targeted(_ element: AXUIElement, windowID: CGWindowID, pid: pid_t, connectionID: Int32) -> Self {
        let worker = Result { () throws(WindowServerError) in
            ProcessAXWorker(pid: pid, connectionID: connectionID, identity: try WindowServerError.catching(as: { _ in .noSuchProcess }, { try ProcessInstance(of: pid) }))
        }
        return hosted(
            by: { requested throws(WindowServerError) in
                switch requested {
                case pid: try worker.get()
                default: throw WindowServerError(.noSuchProcess)
                }
            }, target: (element, windowID))
    }

    // --- [EXECUTION]

    package func perform<Value: Sendable>(pid: pid_t, priority: AXCallPriority = .high, operation: @escaping @Sendable () throws(WindowServerError) -> Value) async throws(WindowServerError) -> Value {
        switch workers {
        case let workers?: try await workers(pid).perform(priority: priority, operation: operation)
        case nil: try operation()
        }
    }

    private static func hosted(by workers: @escaping @Sendable (pid_t) throws(WindowServerError) -> ProcessAXWorker, target: (element: AXUIElement, id: CGWindowID)?) -> Self {
        @Sendable func run<Value: Sendable>(_ pid: pid_t, _ body: @escaping @Sendable (ProcessAXWorker) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
            let worker = try workers(pid)
            return try worker.performSync { () throws(WindowServerError) -> Value in try body(worker) }.get()
        }
        @Sendable func window(_ id: CGWindowID, of worker: ProcessAXWorker) throws(WindowServerError) -> AXUIElement? {
            switch target {
            case let target?: target.id == id ? worker.timed(target.element) : nil
            case nil: try worker.window(id).map(worker.timed)
            }
        }
        @Sendable func existing(_ id: CGWindowID, of worker: ProcessAXWorker) throws(WindowServerError) -> AXUIElement {
            switch try window(id, of: worker) {
            case let located?: located
            case nil: throw WindowServerError(.absent)
            }
        }
        return Self(
            frame: { id, pid throws(WindowServerError) in
                try run(pid) { worker throws(WindowServerError) -> CGRect? in
                    try window(id, of: worker).flatMap { located throws(WindowServerError) -> CGRect? in
                        let read = located.attributeBatch([.position, .size])
                        let dropped = read.slots.contains(where: \.observation.isUnanswered)
                        let refusal = read.values.values.lazy.compactMap(\.refused).first.flatMap { refused in AXError(rawValue: refused.rawValue) } ?? .success
                        return switch (read.answer, dropped, refusal) {
                        case (.success, false, .success): read.values.frame
                        case (.success, false, let status): throw worker.failure(status, window: id)
                        case (.success, true, _): throw WindowServerError(.unanswered)
                        case (let refused, _, _): throw worker.failure(refused, window: id)
                        }
                    }
                }
            },
            role: { id, pid throws(WindowServerError) in
                try run(pid) { worker throws(WindowServerError) -> NSAccessibility.Role? in
                    try window(id, of: worker).flatMap { located throws(WindowServerError) -> NSAccessibility.Role? in
                        let read = located.value(.role)
                        return switch read.answer {
                        case .success: read.value?.text.map(NSAccessibility.Role.init(rawValue:))
                        case let absent where absent.isAbsent: nil
                        case let refused: throw worker.failure(refused, window: id)
                        }
                    }
                }
            },
            isSettable: { attribute, id, pid throws(WindowServerError) in
                try run(pid) { worker throws(WindowServerError) -> Bool in
                    try window(id, of: worker).map { located throws(WindowServerError) -> Bool in
                        let read = located.isSettable(attribute)
                        return switch read.answer {
                        case .success: read.settable
                        case let absent where absent.isAbsent: false
                        case let refused: throw worker.failure(refused, window: id)
                        }
                    } ?? false
                }
            },
            writeFrameAttribute: { attribute, value, id, pid throws(WindowServerError) in
                try run(pid) { worker throws(WindowServerError) -> Void in
                    let located = try existing(id, of: worker)
                    let encoded: CFTypeRef? =
                        switch (attribute, value) {
                        case (_, .bool(let flag)): flag as NSNumber
                        case (.position, .rect(let frame)): AXValue.encode(frame.origin)
                        case (.size, .rect(let frame)): AXValue.encode(frame.size)
                        case (_, .number), (_, .text), (_, .date), (_, .rect): nil
                        }
                    let status: AXError =
                        switch encoded {
                        case let encoded?: located.writeAttribute(attribute, value: encoded)
                        case nil: throw WindowServerError(.invalidValue(value))
                        }
                    try worker.check(status, window: id)
                }
            },
            enhancedUserInterface: { pid throws(WindowServerError) in
                try run(pid) { worker throws(WindowServerError) -> Bool in
                    let read = worker.application.value(.enhancedUserInterface)
                    return switch read.answer {
                    case .success: read.value?.bool ?? false
                    case let absent where absent.isAbsent: false
                    case let refused: throw WindowServerError(refused, process: pid)
                    }
                }
            },
            setEnhancedUserInterface: { enabled, pid throws(WindowServerError) in
                try run(pid) { worker throws(WindowServerError) -> Void in
                    switch worker.application.writeAttribute(.enhancedUserInterface, value: enabled as NSNumber) {
                    case .success: ()
                    case let refused: throw WindowServerError(refused, process: pid, call: .action)
                    }
                }
            },
            performRaise: { id, pid throws(WindowServerError) in
                try run(pid) { worker throws(WindowServerError) -> Void in try worker.check(existing(id, of: worker).performAction(.raise), window: id, call: .action) }
            },
            performSystemMenuAction: { action, id, pid throws(WindowServerError) in
                try run(pid) { worker throws(WindowServerError) -> Void in
                    let located = try existing(id, of: worker)
                    let status: AXError =
                        switch action.route.direct.map({ direct in direct.perform(on: located) }) {
                        case let answered? where !answered.isAbsent: answered
                        case .some, nil: try worker.menuItem(action.route.selector).performAction(.press)
                        }
                    try worker.check(status, window: id, call: .action)
                }
            }, workers: workers)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    fileprivate func press(_ button: NSAccessibility.Attribute) -> AXError {
        let read = rawAttribute(button)
        return switch read.answer {
        case .success: read.value.flatMap(Self.decode)?.performAction(.press) ?? .noValue
        case let refused: refused
        }
    }
}
