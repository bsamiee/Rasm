package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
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
}

package enum AXCallPriority: Comparable, CaseIterable, Sendable {
    case low
    case medium
    case high

    fileprivate var queue: DispatchQueue {
        switch self {
        case .high: AXDispatchPool.high
        case .medium: AXDispatchPool.medium
        case .low: AXDispatchPool.low
        }
    }
}

package enum AXWorkerRoute: Sendable {
    case main
    case caller
    case concurrent
}

// --- [MODELS] --------------------------------------------------------------------------

package enum AXCallOutcome<Value: Sendable>: Sendable {
    case success(Value)
    case unresponsive(stall: Duration)
    case circuitOpen(retryAfter: Duration)
    case failed(WindowServerError)

    init(catching operation: () throws(WindowServerError) -> Value) {
        self =
            switch Result(catching: operation) {
            case .success(let value): .success(value)
            case .failure(let error): .failed(error)
            }
    }

    package var value: Value? {
        switch self {
        case .success(let value): value
        case .unresponsive, .circuitOpen, .failed: nil
        }
    }

    package func map<Mapped: Sendable>(_ transform: (Value) -> Mapped) -> AXCallOutcome<Mapped> {
        switch self {
        case .success(let value): .success(transform(value))
        case .unresponsive(let stall): .unresponsive(stall: stall)
        case .circuitOpen(let retryAfter): .circuitOpen(retryAfter: retryAfter)
        case .failed(let error): .failed(error)
        }
    }

    package func get() throws(WindowServerError) -> Value {
        switch self {
        case .success(let value): value
        case .unresponsive, .circuitOpen: throw WindowServerError(.unresponsive)
        case .failed(let error): throw error
        }
    }
}

extension AXCallOutcome: Equatable where Value: Equatable {}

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
        (self.maxConcurrentRequests, self.factsCapacity) = (max(1, maxConcurrentRequests), max(0, factsCapacity))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private enum AXDispatchPool {
    static let high = DispatchQueue(label: "WindowServer.ax.high", qos: .userInteractive, attributes: .concurrent)
    static let medium = DispatchQueue(label: "WindowServer.ax.medium", qos: .userInitiated, attributes: .concurrent)
    static let low = DispatchQueue(label: "WindowServer.ax.low", qos: .utility, attributes: .concurrent)
}

package final class ProcessAXWorker: Sendable {
    // --- [TYPES]

    private enum Circuit: Sendable {
        case closed(failures: Int)
        case open(until: ContinuousClock.Instant)

        func tripped(_ threshold: Int, until deadline: ContinuousClock.Instant) -> Self {
            let failures =
                switch self {
                case .closed(let failures): failures + 1
                case .open: 1
                }
            return failures >= threshold ? .open(until: deadline) : .closed(failures: failures)
        }
    }

    private enum PendingSlot<Value: Sendable>: Sendable {
        case pending
        case waiting(CheckedContinuation<AXCallOutcome<Value>, Never>)
        case finished
    }

    private struct Live: Sendable {
        var inFlight: [UUID: @Sendable () -> Void] = [:]
        var observers: [UUID: @Sendable () -> Void] = [:]
        var facts: OrderedDictionary<AXUIElement, AXElementFacts> = [:]

        mutating func lookup(_ element: AXUIElement) -> AXElementFacts? {
            facts.removeValue(forKey: element).map { known in
                facts[element] = known
                return known
            }
        }

        mutating func learn(_ element: AXUIElement, _ learned: AXElementFacts?, capacity: Int) {
            facts[element] = capacity > 0 ? learned : nil
            facts.removeFirst(max(0, facts.count - capacity))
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

    private static let activeWorkersKey = "WindowServer.ProcessAXWorker.active"

    private let pid: pid_t
    private let policy: AXWorkerPolicy
    private let route: AXWorkerRoute
    private let identity: ProcessInstance?
    private let currentInstant: @Sendable () -> ContinuousClock.Instant
    private let stall: @Sendable () -> Duration?
    private let startObserver:
        (
            @Sendable (pid_t, [NSAccessibility.Notification], @escaping @Sendable ((notification: NSAccessibility.Notification, window: CGWindowID?)) -> Void) throws(WindowServerError) ->
                @Sendable () -> Void
        )?
    private let windows: AXWindowIdentityCache
    private let state = Mutex(State(live: Live()))

    private var cancellation: WindowServerError { WindowServerError(.cancelled) }

    // --- [INITIALIZATION]

    package init(
        pid: pid_t, connectionID: Int32, policy: AXWorkerPolicy = .default, responsivenessProbe: (@Sendable (pid_t, Int32) -> Duration?)? = nil,
        startObserver: (
            @Sendable (pid_t, [NSAccessibility.Notification], @escaping @Sendable ((notification: NSAccessibility.Notification, window: CGWindowID?)) -> Void) throws(WindowServerError) ->
                @Sendable () -> Void
        )? = nil, currentInstant: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, route: AXWorkerRoute? = nil, identity: ProcessInstance? = nil
    ) {
        (self.pid, self.policy, self.identity, self.currentInstant, self.startObserver) = (pid, policy, identity, currentInstant, startObserver)
        let own = pid == getpid()
        self.route =
            switch (route, own) {
            case (let chosen?, _): chosen
            case (nil, true): .main
            case (nil, false): .concurrent
            }
        let cachedSerial = Mutex<ProcessSerial?>(own ? nil : ProcessSerial.of(pid))
        stall =
            switch (own, responsivenessProbe) {
            case (true, _): { nil }
            case (false, let probe?): { probe(pid, connectionID) }
            case (false, nil):
                {
                    let serial = cachedSerial.withLock { held -> ProcessSerial? in
                        switch held {
                        case let known?: return known
                        case nil:
                            let found = ProcessSerial.of(pid)
                            held = found
                            return found
                        }
                    }
                    return serial.flatMap { serial in
                        switch Result(catching: { () throws(WindowServerError) in try serial.pendingEventAge(connectionID: connectionID) }) {
                        case .success(let age): age
                        case .failure: nil
                        }
                    }
                }
            }
        windows = AXWindowIdentityCache(pid: pid, policy: policy)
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

    package func perform<Value: Sendable>(priority: AXCallPriority = .medium, operation: @escaping @Sendable () throws(WindowServerError) -> Value) async -> AXCallOutcome<Value> {
        await schedule(priority: priority) { self.execute(operation) }
    }

    fileprivate func performSync<Value: Sendable>(_ operation: @escaping @Sendable () throws(WindowServerError) -> Value) -> AXCallOutcome<Value> {
        let active = Thread.current.threadDictionary[Self.activeWorkersKey] as? Set<ObjectIdentifier> ?? []
        return switch (active.contains(ObjectIdentifier(self)), route, Task.isCancelled) {
        case (true, _, _): AXCallOutcome(catching: operation)
        case (false, _, true): .failed(cancellation)
        case (false, .main, false): CFRunLoopGetMain().run { self.execute(operation) }
        case (false, .caller, false), (false, .concurrent, false): execute(operation)
        }
    }

    package func access<Value: Sendable>(
        _ element: AXUIElement, priority: AXCallPriority = .medium, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async -> AXCallOutcome<Value> { await perform(priority: priority) { () throws(WindowServerError) in try operation(self.timed(element)) } }

    package func readAttributes(
        of elements: [AXUIElement], attributes requested: [NSAccessibility.Attribute], priority: AXCallPriority = .medium, maxConcurrent: Int? = nil
    ) async -> AXCallOutcome<[AXAttributeBatch]> {
        elements.isEmpty
            ? .success([])
            : await runBatch(
                of: elements, priority: priority, maxConcurrent: maxConcurrent,
                onSkip: { _ in AXAttributeBatch(answer: .cannotComplete, slots: requested.map { attribute in AXAttributeBatch.Slot(attribute: attribute, observation: .unanswered) }) },
                reading: { [self] element in
                    let batch = timed(element).attributeBatch(requested)
                    return (batch, batch.answer == .success ? nil : WindowServerError(batch.answer, process: pid))
                })
    }

    package func readElements(
        of elements: [AXUIElement], requesting request: @escaping @Sendable (AXUIElement) -> AXElementRequest = { _ in .standard }, priority: AXCallPriority = .medium, maxConcurrent: Int? = nil
    ) async -> AXCallOutcome<[Result<AXElementRead, WindowServerError>]> {
        elements.isEmpty
            ? .success([])
            : await runBatch(
                of: elements, priority: priority, maxConcurrent: maxConcurrent, onSkip: Result.failure,
                reading: { [self] element in
                    let outcome = Result { () throws(WindowServerError) in try decodeElement(element, requesting: request(element)) }
                    return (outcome, outcome[case: \.failure])
                })
    }

    package func forget(_ elements: some Sequence<AXUIElement>) { state.withLock { held in elements.forEach { element in held.live?.facts[element] = nil } } }

    package func notifications(for events: [NSAccessibility.Notification]) async throws(WindowServerError) -> AsyncStream<(notification: NSAccessibility.Notification, window: CGWindowID?)> {
        let (stream, continuation) = AsyncStream.makeStream(of: (notification: NSAccessibility.Notification, window: CGWindowID?).self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { held in held.live?.observers.removeValue(forKey: id) }?() }
        try await perform { [self] () throws(WindowServerError) in
            let stop: @Sendable () -> Void =
                switch startObserver {
                case let start?: try start(pid, events) { event in continuation.yield(event) }
                case nil:
                    try { () throws(WindowServerError) -> @Sendable () -> Void in
                        let (raw, rawContinuation) = AsyncStream.makeStream(of: (handle: AXElementHandle, notification: NSAccessibility.Notification).self)
                        let detach = try AXObserverSession(pid: pid) { element, notification, _ in rawContinuation.yield((AXElementHandle(element), notification)) }.register(events)
                        let relay = Task { [weak self, windows] in
                            await raw.forEach { entry in
                                let element = entry.handle.element
                                let known: CGWindowID? =
                                    switch entry.notification {
                                    case .uiElementDestroyed: windows.remove(element)
                                    default:
                                        switch windows.id(of: element) {
                                        case let cached?: cached
                                        case nil: (await self?.access(element) { target in target.drawingWindowID }).flatMap(\.value).flatMap(\.self)
                                        }
                                    }
                                switch (entry.notification, known) {
                                case (.windowCreated, let windowID?): _ = await self?.access(element, priority: .medium) { target in windows.store(target, for: windowID) }
                                default: ()
                                }
                                continuation.yield((entry.notification, known))
                            }
                        }
                        return {
                            detach()
                            rawContinuation.finish()
                            relay.cancel()
                        }
                    }()
                }
            let finish: @Sendable () -> Void = {
                stop()
                continuation.finish()
            }
            state.withLock { held in held.observe(id, until: finish) }?()
        }.get()
        return stream
    }

    // --- [EXECUTION]

    private func schedule<Value: Sendable>(priority: AXCallPriority, _ work: @escaping @Sendable () -> AXCallOutcome<Value>) async -> AXCallOutcome<Value> {
        switch route {
        case .main: await MainActor.run(body: work)
        case .caller: Task.isCancelled ? .failed(cancellation) : work()
        case .concurrent: await dispatch(priority: priority, work)
        }
    }

    private func runBatch<Item: Sendable>(
        of elements: [AXUIElement], priority: AXCallPriority, maxConcurrent: Int?, onSkip: @escaping @Sendable (WindowServerError) -> Item,
        reading read: @escaping @Sendable (AXUIElement) -> (item: Item, error: WindowServerError?)
    ) async -> AXCallOutcome<[Item]> {
        switch preflight() as AXCallOutcome<[Item]>? {
        case let refused?:
            recordCircuit(for: refused)
            return refused
        case nil: ()
        }
        let unique = Array(OrderedSet(elements)).map(AXElementHandle.init)
        let timedOut = Mutex(0)
        let failureThreshold = policy.circuitBreakerFailureThreshold
        let outcomes = await unique.concurrentMap(maxConcurrent: max(1, maxConcurrent ?? policy.maxConcurrentRequests)) { [self] handle in
            (
                handle: handle,
                outcome: await schedule(priority: priority) { () -> AXCallOutcome<(item: Item, error: WindowServerError?, elapsed: Duration)> in
                    switch timedOut.withLock({ count in count >= failureThreshold }) {
                    case true: return .unresponsive(stall: .zero)
                    case false:
                        let started = self.currentInstant()
                        let entry = read(handle.element)
                        let elapsed = started.duration(to: self.currentInstant())
                        _ = entry.error.flatMap { error in self.tripsCircuit(error, elapsed: elapsed) ? timedOut.withLock { count in count += 1 } : nil }
                        return .success((item: entry.item, error: entry.error, elapsed: elapsed))
                    }
                }
            )
        }
        let skipped = WindowServerError(.unresponsive)
        let settled = outcomes.reduce(into: (pairs: [(AXUIElement, (item: Item, error: WindowServerError?, elapsed: Duration))](), cancelled: AXCallOutcome<[Item]>?.none)) { acc, entry in
            switch entry.outcome {
            case .success(let triple): acc.pairs.append((entry.handle.element, triple))
            case .failed(let error) where error.reason == .cancelled: acc.cancelled = acc.cancelled ?? .failed(error)
            case .unresponsive, .circuitOpen: acc.pairs.append((entry.handle.element, (item: onSkip(skipped), error: skipped, elapsed: .zero)))
            case .failed(let error): acc.pairs.append((entry.handle.element, (item: onSkip(error), error: error, elapsed: .zero)))
            }
        }
        switch settled.cancelled {
        case let failed?: return failed
        case nil: ()
        }
        let byElement = Dictionary(settled.pairs) { first, _ in first }
        let circuitUpdate: (outcome: AXCallOutcome<Void>, elapsed: Duration)? =
            settled.pairs.contains(where: { _, entry in entry.error == nil })
            ? (.success(()), .zero)
            : settled.pairs.lazy.compactMap { _, entry in entry.error.map { error in (error: error, elapsed: entry.elapsed) } }.first { entry in tripsCircuit(entry.error, elapsed: entry.elapsed) }.map
            { failure in (.failed(failure.error), failure.elapsed) }
        _ = circuitUpdate.map { update in recordCircuit(for: update.outcome, elapsed: update.elapsed) }
        let ordered = elements.compactMap { element in byElement[element]?.item }
        return ordered.count == elements.count ? .success(ordered) : .failed(cancellation)
    }

    private func dispatch<Value: Sendable>(priority: AXCallPriority, _ work: @escaping @Sendable () -> AXCallOutcome<Value>) async -> AXCallOutcome<Value> {
        let id = UUID()
        let slot = Mutex<PendingSlot<Value>>(.pending)
        @Sendable func finish(_ outcome: AXCallOutcome<Value>) {
            let continuation: CheckedContinuation<AXCallOutcome<Value>, Never>? = slot.withLock { current in
                switch current {
                case .waiting(let continuation):
                    current = .finished
                    return continuation
                case .pending:
                    current = .finished
                    return nil
                case .finished: return nil
                }
            }
            _ = state.withLock { held in held.live?.inFlight.removeValue(forKey: id) }
            continuation?.resume(returning: outcome)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let admitted: Bool = slot.withLock { current in
                    switch current {
                    case .pending:
                        current = .waiting(continuation)
                        return true
                    case .finished, .waiting: return false
                    }
                }
                let live: Bool =
                    admitted
                    && state.withLock { held in
                        held.live?.inFlight[id] = { finish(.failed(self.cancellation)) }
                        return held.live != nil
                    }
                switch (admitted, live) {
                case (true, true):
                    priority.queue.async {
                        let pending: (() -> Void)? = slot.withLock { current in
                            switch current {
                            case .waiting: { finish(work()) }
                            case .pending, .finished: nil
                            }
                        }
                        pending?()
                    }
                case (true, false): finish(.failed(cancellation))
                case (false, _): continuation.resume(returning: .failed(cancellation))
                }
            }
        } onCancel: {
            finish(.failed(cancellation))
        }
    }

    private func preflight<Value: Sendable>() -> AXCallOutcome<Value>? {
        let now = currentInstant()
        let (running, circuit) = state.withLock { held in (held.live != nil, held.circuit) }
        let refusals: [() -> AXCallOutcome<Value>?] = [
            { [self] in Task.isCancelled || !running ? .failed(cancellation) : nil },
            { [self] in identity.flatMap { expected -> AXCallOutcome<Value>? in expected.hasExited ? .failed(WindowServerError(.noSuchProcess)) : nil } },
            {
                switch circuit {
                case .open(let until) where now < until: .circuitOpen(retryAfter: now.duration(to: until))
                case .open, .closed: nil
                }
            }, { [self] in stall().flatMap { age -> AXCallOutcome<Value>? in age >= policy.unresponsiveStallThreshold ? .unresponsive(stall: age) : nil } }
        ]
        return refusals.lazy.compactMap { refusal in refusal() }.first
    }

    private func tripsCircuit(_ error: WindowServerError, elapsed: Duration) -> Bool {
        switch error.reason {
        case .unresponsive: true
        case .unanswered, .unansweredMayHaveRun: elapsed >= policy.messagingTimeout / 2 || stall().map { age in age >= policy.unresponsiveStallThreshold } == true
        case .privacy, .accessibility, .windowServer, .system, .foundation, .rendering, .absent, .invalidValue, .notOpen, .refused, .readBack, .attempts, .noSuchProcess, .noBackingStore, .cancelled:
            false
        }
    }

    private func recordCircuit<Value: Sendable>(for outcome: AXCallOutcome<Value>, elapsed: Duration = .zero) {
        let tripped: Bool =
            switch outcome {
            case .unresponsive: true
            case .failed(let error): tripsCircuit(error, elapsed: elapsed)
            case .success, .circuitOpen: false
            }
        let deadline = currentInstant().advanced(by: policy.circuitBreakerCooldown)
        state.withLock { held in
            held.circuit =
                switch (outcome, tripped) {
                case (.success, _): .closed(failures: 0)
                case (_, true): held.circuit.tripped(policy.circuitBreakerFailureThreshold, until: deadline)
                case (_, false): held.circuit
                }
        }
    }

    private func execute<Value: Sendable>(_ operation: () throws(WindowServerError) -> Value) -> AXCallOutcome<Value> {
        let (outcome, elapsed): (AXCallOutcome<Value>, Duration) =
            switch preflight() as AXCallOutcome<Value>? {
            case let refused?: (refused, .zero)
            case nil:
                { () -> (AXCallOutcome<Value>, Duration) in
                    let started = currentInstant()
                    let prior = Thread.current.threadDictionary[Self.activeWorkersKey] as? Set<ObjectIdentifier> ?? []
                    Thread.current.threadDictionary[Self.activeWorkersKey] = prior.union([ObjectIdentifier(self)])
                    defer { Thread.current.threadDictionary[Self.activeWorkersKey] = prior.isEmpty ? nil : prior }
                    let result = AXCallOutcome(catching: operation)
                    return (result, started.duration(to: currentInstant()))
                }()
            }
        recordCircuit(for: outcome, elapsed: elapsed)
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
        let target = timed(element)
        var handles = [target]
        let intern = { (ref: AXUIElement) in
            handles.append(ref)
            return AccessibilityElement.ID(rawValue: handles.count - 1)
        }
        let known = state.withLock { held in held.live?.lookup(element) }
        let (answer, read, learned) = target.element(0, requesting: request, known: known, interning: intern)
        switch learned {
        case let facts?: state.withLock { held in held.live?.learn(element, facts, capacity: policy.factsCapacity) }
        case nil: ()
        }
        return switch answer {
        case .success: AXElementRead(element: read, handles: handles)
        case let refused: throw WindowServerError(refused, process: pid)
        }
    }

    fileprivate func window(_ id: CGWindowID) throws(WindowServerError) -> AXUIElement? {
        switch windows.element(for: id) {
        case let cached?: cached
        case nil:
            switch application.elements(.windows) {
            case (.success, let listed):
                (listed ?? []).first { element in element.drawingWindowID == id }.map { (element: AXUIElement) -> AXUIElement in
                    windows.store(element, for: id)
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
                    var children: [AXUIElement] = []
                    let values = node.attributeBatch([.identifier, .children]) { child in
                        children.append(child)
                        return AccessibilityElement.ID(rawValue: children.count - 1)
                    }.values
                    return (node, values[.identifier]?.text == identifier, children)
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

    private let connectionID: Int32
    private let policy: AXWorkerPolicy
    private struct Worker: Sendable {
        let worker: ProcessAXWorker
        let watch: Task<Void, Never>

        func retire() {
            watch.cancel()
            worker.shutdown()
        }
    }

    private let workers = Mutex<[ProcessInstance: Worker]?>([:])

    // --- [INITIALIZATION]

    package init(connectionID: Int32, policy: AXWorkerPolicy = .default) { (self.connectionID, self.policy) = (connectionID, policy) }

    deinit { shutdown() }

    // --- [OPERATIONS]

    package func shutdown() { workers.withLock { table in table.take() }?.values.forEach { held in held.retire() } }

    package func resetCircuit(for pid: pid_t) { workers.withLock { table in table?.first { instance, _ in instance.pid == pid }?.value.worker }?.resetCircuit() }

    package func worker(for pid: pid_t) throws(WindowServerError) -> ProcessAXWorker {
        let (held, retired) = try workers.withLock { table throws(WindowServerError) -> (Worker, [Worker]) in
            switch (table != nil, table?.first { instance, _ in instance.pid == pid }?.value) {
            case (false, _): throw .init(.cancelled)
            case (_, let held?): return (held, [])
            case (true, nil):
                let identity = try WindowServerError.catching(as: { _ in .noSuchProcess }, { try ProcessInstance(of: pid) })
                let retired = table?.filter { instance, _ in instance.hasExited } ?? [:]
                let held = Worker(worker: ProcessAXWorker(pid: pid, connectionID: connectionID, policy: policy, identity: identity), watch: watch(identity))
                retired.keys.forEach { instance in table?[instance] = nil }
                table?[identity] = held
                return (held, Array(retired.values))
            }
        }
        retired.forEach { obsolete in obsolete.retire() }
        return held.worker
    }

    package func readElements(
        _ elements: [AXUIElement], requesting request: @escaping @Sendable (AXUIElement) -> AXElementRequest = { _ in .standard }, priority: AXCallPriority = .medium, maxConcurrent: Int? = nil
    ) async -> [AXCallOutcome<AXElementRead>] {
        await fanOut(elements) { worker, group in await worker.readElements(of: group, requesting: request, priority: priority, maxConcurrent: maxConcurrent) }
    }

    package func readAttributes(
        of elements: [AXUIElement], attributes requested: [NSAccessibility.Attribute], priority: AXCallPriority = .medium, maxConcurrent: Int? = nil
    ) async -> [AXCallOutcome<AXAttributeBatch>] {
        await fanOut(elements) { worker, group in await worker.readAttributes(of: group, attributes: requested, priority: priority, maxConcurrent: maxConcurrent).map { $0.map(Result.success) } }
    }

    private func fanOut<Value: Sendable>(
        _ elements: [AXUIElement], reading: @escaping @Sendable (ProcessAXWorker, [AXUIElement]) async -> AXCallOutcome<[Result<Value, WindowServerError>]>
    ) async -> [AXCallOutcome<Value>] {
        let unique = Array(OrderedSet(elements))
        let grouped = Dictionary(grouping: unique) { element in element.process }.mapValues { group in group.map(AXElementHandle.init) }
        let cohorts: [[(AXElementHandle, AXCallOutcome<Value>)]] = await grouped.concurrentMap(maxConcurrent: max(1, grouped.count)) { [self] entry in
            let (pid, group) = (entry.key, entry.value)
            return switch pid.flatMap({ pid in Result { () throws(WindowServerError) in try worker(for: pid) } }) {
            case .success(let worker):
                switch await reading(worker, group.map(\.element)) {
                case .success(let reads):
                    zip(group, reads).map { handle, read in
                        switch read {
                        case .success(let value): (handle, .success(value))
                        case .failure(let error): (handle, .failed(error))
                        }
                    }
                case .unresponsive(let stall): group.map { handle in (handle, .unresponsive(stall: stall)) }
                case .circuitOpen(let retryAfter): group.map { handle in (handle, .circuitOpen(retryAfter: retryAfter)) }
                case .failed(let error): group.map { handle in (handle, .failed(error)) }
                }
            case .failure(let error): group.map { handle in (handle, .failed(error)) }
            case nil: group.map { handle in (handle, .failed(WindowServerError(.notOpen))) }
            }
        }
        let settled = Dictionary(cohorts.joined().map { handle, outcome in (handle.element, outcome) }) { first, _ in first }
        return elements.map { element in settled[element] ?? .failed(WindowServerError(.cancelled)) }
    }

    private func watch(_ identity: ProcessInstance) -> Task<Void, Never> {
        Task { [weak self] in
            let exited = await identity.exits().first { outcome in outcome.is(\.success) || identity.hasExited }
            exited.flatMap { _ in self?.workers.withLock { table in table?.removeValue(forKey: identity) } }?.retire()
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
        let worker: ProcessAXWorker? =
            switch Result(catching: { () throws(Errno) in try ProcessInstance(of: pid) }) {
            case .success(let identity): ProcessAXWorker(pid: pid, connectionID: connectionID, identity: identity)
            case .failure: nil
            }
        return hosted(
            by: { requested throws(WindowServerError) in
                switch (worker, requested) {
                case (let worker?, pid): worker
                case (.some, _), (nil, _): throw WindowServerError(.noSuchProcess)
                }
            }, target: (element, windowID))
    }

    // --- [EXECUTION]

    package func perform<Value: Sendable>(pid: pid_t, priority: AXCallPriority = .high, operation: @escaping @Sendable () throws(WindowServerError) -> Value) async throws(WindowServerError) -> Value {
        switch workers {
        case let workers?: try await workers(pid).perform(priority: priority, operation: operation).get()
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
                        case .attributeUnsupported, .noValue: nil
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
                        case .attributeUnsupported, .noValue: false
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
                    case .success, .attributeUnsupported, .noValue: read.value?.bool ?? false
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
                    let (direct, selector): (AXError, Selector) =
                        switch action {
                        case .enterFullScreen: (located.writeAttribute(.fullScreen, value: true as NSNumber), #selector(NSWindow.toggleFullScreen(_:)))
                        case .minimize: (located.writeAttribute(.minimized, value: true as NSNumber), #selector(NSWindow.performMiniaturize(_:)))
                        case .close: (located.press(.closeButton), #selector(NSWindow.performClose(_:)))
                        case .zoom: (located.press(.zoomButton), #selector(NSWindow.performZoom(_:)))
                        case .minimizeAll: (.notImplemented, #selector(NSApplication.miniaturizeAll(_:)))
                        case .fill: (.notImplemented, #selector(NSWindow._zoomFill(_:)))
                        case .center: (.notImplemented, #selector(NSWindow._zoomCenter(_:)))
                        case .leftHalf: (.notImplemented, #selector(NSWindow._zoomLeft(_:)))
                        case .rightHalf: (.notImplemented, #selector(NSWindow._zoomRight(_:)))
                        case .topHalf: (.notImplemented, #selector(NSWindow._zoomTop(_:)))
                        case .bottomHalf: (.notImplemented, #selector(NSWindow._zoomBottom(_:)))
                        case .topLeftQuarter: (.notImplemented, #selector(NSWindow._zoomTopLeft(_:)))
                        case .topRightQuarter: (.notImplemented, #selector(NSWindow._zoomTopRight(_:)))
                        case .bottomLeftQuarter: (.notImplemented, #selector(NSWindow._zoomBottomLeft(_:)))
                        case .bottomRightQuarter: (.notImplemented, #selector(NSWindow._zoomBottomRight(_:)))
                        case .returnToPreviousSize: (.notImplemented, #selector(NSWindow._zoomUndo(_:)))
                        }
                    let status: AXError =
                        switch direct {
                        case .attributeUnsupported, .actionUnsupported, .noValue, .notImplemented: try worker.menuItem(selector).performAction(.press)
                        case let answered: answered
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
