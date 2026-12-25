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
internal import OrderedCollections
package import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

package final class ProcessAXWorker: Sendable {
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

    private enum Observation: Sendable {
        case starting
        case running(finish: @Sendable () -> Void)
    }

    private struct Turn: Sendable {
        let id = UUID()
        let priority: AccessibilityService.Priority
        let admission = Deferred<Void, WindowServerError>()
    }

    private struct Live: Sendable {
        var running: Set<UUID> = []
        var waiting: [Turn] = []
        var observers: [UUID: Observation] = [:]
        var facts: BoundedCache<AXUIElement, AXUIElement.Facts>
        var tabs: TabGroups<AXElementHandle>
        var hidden: HiddenWindows

        mutating func enter(_ turn: Turn, limit: Int) -> Turn? {
            waiting.insert(turn, at: waiting.firstIndex { queued in turn.priority > queued.priority } ?? waiting.endIndex)
            return admit(limit: limit)
        }

        mutating func leave(_ turn: Turn, limit: Int) -> Turn? {
            running.remove(turn.id)
            waiting.removeAll { queued in queued.id == turn.id }
            return admit(limit: limit)
        }

        private mutating func admit(limit: Int) -> Turn? {
            switch waiting.first {
            case let next? where running.count < limit:
                waiting.removeFirst()
                running.insert(next.id)
                return next
            case .some, nil: return nil
            }
        }
    }

    private struct State: Sendable {
        var live: Live?
        var circuit = Circuit.closed(failures: 0)

        mutating func observe(_ id: UUID, until finish: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
            switch live?.observers[id] {
            case .some:
                live?.observers[id] = .running(finish: finish)
                return nil
            case nil: return finish
            }
        }

        mutating func endObservation(_ id: UUID) -> (@Sendable () -> Void)? {
            switch live?.observers.removeValue(forKey: id) {
            case .running(let finish)?: finish
            case .starting?, nil: nil
            }
        }
    }

    @TaskLocal private static var entered: Set<ObjectIdentifier> = []

    package let pid: pid_t
    private let own: Bool
    private let policy: AccessibilityService.Policy
    private let identity: ProcessInstance?
    private let currentInstant: @Sendable () -> ContinuousClock.Instant
    private let stall: @Sendable () throws(WindowServerError) -> Duration?
    private let windows: AXWindowIdentityCache
    private let state: Mutex<State>

    package init(
        pid: pid_t, connectionID: Int32, policy: AccessibilityService.Policy = .init(), stall: (@Sendable () throws(WindowServerError) -> Duration?)? = nil,
        currentInstant: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, identity: ProcessInstance? = nil
    ) {
        let serial = Mutex<ProcessSerial?>(nil)
        own = pid == getpid()
        (self.pid, self.policy, self.identity, self.currentInstant) = (pid, policy, identity, currentInstant)
        self.stall =
            switch stall {
            case let stall?: stall
            case nil:
                { () throws(WindowServerError) in
                    let found = serial.withLock { held in
                        held = held ?? ProcessSerial.of(pid)
                        return held
                    }
                    return try found?.pendingEventAge(connectionID: connectionID)
                }
            }
        windows = AXWindowIdentityCache(pid: pid, policy: policy)
        state = Mutex(
            State(live: Live(facts: BoundedCache(capacity: policy.factsCapacity), tabs: TabGroups(capacity: policy.windowCacheCapacity), hidden: HiddenWindows(capacity: policy.windowCacheCapacity))))
    }

    deinit { shutdown() }

    package func shutdown() {
        let ended = state.withLock { held in held.live.take() }
        ended?.waiting.forEach { turn in turn.admission.resolve(with: .failure(cancellation)) }
        ended?.observers.values.forEach { observation in
            switch observation {
            case .running(let finish): finish()
            case .starting: ()
            }
        }
        windows.invalidate()
    }

    private var cancellation: WindowServerError { WindowServerError.cancelled }

    private var width: Int { max(1, policy.maxConcurrentRequests) }

    private var threshold: Int { max(1, policy.circuitBreakerFailureThreshold) }

    // --- [SCHEDULING]

    package func perform<Value: Sendable>(
        priority: AccessibilityService.Priority = .medium, ignoringCircuit: Bool = false, operation: @escaping @Sendable () throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value { try await schedule(priority: priority) { ignoringCircuit ? self.enter(operation) : self.execute(operation) }.get() }

    fileprivate func performSync<Value: Sendable>(_ operation: @escaping @Sendable () throws(WindowServerError) -> Value) -> Result<Value, WindowServerError> {
        switch (Self.entered.contains(ObjectIdentifier(self)), own, Task.isCancelled) {
        case (true, _, _): Result(catching: operation)
        case (false, _, true): .failure(cancellation)
        case (false, true, false): CFRunLoopGetMain().run { self.execute(operation) }
        case (false, false, false): execute(operation)
        }
    }

    package func performBatch<Key: Hashable & Sendable, Value: Sendable>(
        of subjects: [Key], priority: AccessibilityService.Priority = .medium, maxConcurrent: Int? = nil, _ operation: @escaping @Sendable (Key) throws(WindowServerError) -> Value
    ) async -> [Result<Value, WindowServerError>] {
        switch subjects.isEmpty ? nil : preflight() {
        case let refusal?:
            recordCircuit(observeCircuitFailure(refusal, elapsed: .zero))
            return subjects.map { _ in .failure(refusal) }
        case nil:
            let unique = OrderedSet(subjects)
            let failures = Atomic<Int>(0)
            let settled: [(outcome: Result<Value, WindowServerError>, observation: Circuit.Observation)] = await unique.concurrentMap(maxConcurrent: max(1, maxConcurrent ?? width)) { [self] subject in
                let scheduled = await schedule(priority: priority) { [self] () -> Result<(outcome: Result<Value, WindowServerError>, observation: Circuit.Observation), WindowServerError> in
                    switch failures.load(ordering: .relaxed) {
                    case threshold...: return .success((.failure(WindowServerError.unresponsive(stall: .zero)), .ignored))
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

    private func schedule<Value: Sendable>(priority: AccessibilityService.Priority, _ work: @escaping @Sendable () -> Result<Value, WindowServerError>) async -> Result<Value, WindowServerError> {
        switch own {
        case true: await MainActor.run(body: work)
        case false: await dispatch(priority: priority, work)
        }
    }

    @concurrent private func dispatch<Value: Sendable>(
        priority: AccessibilityService.Priority, _ work: @escaping @Sendable () -> Result<Value, WindowServerError>
    ) async -> Result<Value, WindowServerError> {
        let turn = Turn(priority: priority)
        let (isLive, admitted) = state.withLock { held in (held.live != nil, held.live?.enter(turn, limit: width)) }
        admitted?.admission.resolve()
        defer { state.withLock { held in held.live?.leave(turn, limit: width) }?.admission.resolve() }
        return switch await isLive ? turn.admission.outcome() : nil {
        case .success?: await withTaskExecutorPreference(priority.executor) { work() }
        case .failure(let refusal)?: .failure(refusal)
        case nil: .failure(cancellation)
        }
    }

    private func execute<Value: Sendable>(_ operation: () throws(WindowServerError) -> Value) -> Result<Value, WindowServerError> {
        let started = currentInstant()
        let outcome = preflight().map(Result<Value, WindowServerError>.failure) ?? enter(operation)
        recordCircuit(observeCircuit(outcome, elapsed: started.duration(to: currentInstant())))
        return outcome
    }

    private func enter<Value: Sendable>(_ operation: () throws(WindowServerError) -> Value) -> Result<Value, WindowServerError> {
        Self.$entered.withValue(Self.entered.union([ObjectIdentifier(self)])) { Result(catching: operation) }
    }

    // --- [CIRCUIT]

    package func resetCircuit() { state.withLock { held in held.circuit = .closed(failures: 0) } }

    private func preflight() -> WindowServerError? {
        let now = currentInstant()
        let (running, circuit) = state.withLock { held in (held.live != nil, held.circuit) }
        return switch (Task.isCancelled || !running, identity?.hasExited == true, circuit) {
        case (true, _, _): cancellation
        case (false, true, _): WindowServerError.noSuchProcess
        case (false, false, .open(let until)) where now < until: WindowServerError.circuitOpen(retryAfter: now.duration(to: until))
        case (false, false, .open), (false, false, .closed):
            switch Result(catching: { () throws(WindowServerError) in try measuredStall() }) {
            case .success(let age?): WindowServerError.unresponsive(stall: age)
            case .success(nil): nil
            case .failure(let error): error
            }
        }
    }

    private func measuredStall() throws(WindowServerError) -> Duration? { try (own ? nil : stall()).flatMap { age in age >= policy.unresponsiveStallThreshold ? age : nil } }

    private func observeCircuit<Value>(_ outcome: Result<Value, WindowServerError>, elapsed: Duration) -> Circuit.Observation {
        switch outcome {
        case .success: .answered
        case .failure(let error): observeCircuitFailure(error, elapsed: elapsed)
        }
    }

    private func observeCircuitFailure(_ error: WindowServerError, elapsed: Duration) -> Circuit.Observation {
        switch error {
        case .unresponsive: .failed(1)
        case .unanswered, .unansweredMayHaveRun: elapsed >= policy.messagingTimeout / 2 || (try? measuredStall()) != nil ? .failed(1) : .ignored
        case .privacy, .accessibility, .windowServer, .system, .foundation, .rendering, .absent, .invalidValue, .notOpen, .refused, .readBack, .recoveryPending, .aggregate, .noSuchProcess,
            .circuitOpen, .noBackingStore, .cancelled:
            .ignored
        }
    }

    private func recordCircuit(_ observation: Circuit.Observation) {
        switch observation {
        case .answered: resetCircuit()
        case .failed(let count):
            let deadline = currentInstant().advanced(by: policy.circuitBreakerCooldown)
            state.withLock { held in held.circuit = held.circuit.tripped(threshold, by: count, until: deadline) }
        case .ignored: ()
        }
    }

    // --- [ELEMENTS]

    package var application: AXUIElement { timed(AXUIElementCreateApplication(pid)) }

    package func timed(_ element: AXUIElement) -> AXUIElement {
        _ = AXUIElementSetMessagingTimeout(element, Float(policy.messagingTimeout / .seconds(1)))
        return element
    }

    package func visit<Value>(_ elements: [AXUIElement], _ read: (AXUIElement) throws(WindowServerError) -> Value) throws(WindowServerError) -> [Value] {
        try elements.map { element throws(WindowServerError) in
            try WindowServerError.checkCancellation()
            return try read(timed(element))
        }
    }

    func bounded(_ element: AXUIElement, within allowance: Duration) -> AXError { AXUIElementSetMessagingTimeout(element, Float(min(allowance, policy.messagingTimeout) / .seconds(1))) }

    package func access<Value: Sendable>(
        _ element: AXUIElement, priority: AccessibilityService.Priority = .medium, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value { try await perform(priority: priority) { () throws(WindowServerError) in try operation(self.timed(element)) } }

    package func access<Value: Sendable>(
        _ elements: [AXUIElement], priority: AccessibilityService.Priority = .medium, maxConcurrent: Int? = nil, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async -> [Result<Value, WindowServerError>] {
        await performBatch(of: elements.map(AXElementHandle.init), priority: priority, maxConcurrent: maxConcurrent) { [self] handle throws(WindowServerError) in try operation(timed(handle.element)) }
    }

    package func attributes(
        _ names: [NSAccessibility.Attribute], of elements: [AXUIElement], priority: AccessibilityService.Priority = .medium, maxConcurrent: Int? = nil
    ) async -> [Result<AXUIElement.Attributes, WindowServerError>] {
        await access(elements, priority: priority, maxConcurrent: maxConcurrent) { element throws(WindowServerError) in try element.attributes(names).answered() }
    }

    package func read(
        _ elements: [AXUIElement], requesting request: @escaping @Sendable (AXUIElement) -> AXUIElement.Request = { _ in .standard }, priority: AccessibilityService.Priority = .medium,
        maxConcurrent: Int? = nil
    ) async -> [Result<AXUIElement.Read, WindowServerError>] {
        await access(elements, priority: priority, maxConcurrent: maxConcurrent) { [self] element throws(WindowServerError) in
            let (read, facts) = element.snapshot(requesting: request(element), known: state.withLock { held in held.live?.facts[element] })
            switch facts {
            case let facts?: state.withLock { held in held.live?.facts[element] = facts }
            case nil: ()
            }
            try read.attributes.answer.check(process: pid)
            return read
        }
    }

    package func forget(_ elements: some Sequence<AXUIElement>) { state.withLock { held in elements.forEach { element in held.live?.facts[element] = nil } } }

    fileprivate func menuItem(_ selector: Selector) throws(WindowServerError) -> AXUIElement {
        let bar = try application.elements(.menuBar)
        return try menuItem(identified: NSStringFromSelector(selector), in: bar, seen: Set(bar), depth: policy.menuSearchDepth)
    }

    private func menuItem(identified identifier: String, in level: [AXUIElement], seen: Set<AXUIElement>, depth: Int) throws(WindowServerError) -> AXUIElement {
        let scanned = try visit(level) { node in (node, read: node.attributes([.identifier, .children])) }
        let below = OrderedSet(scanned.flatMap { _, read in read.elements(.children) }).subtracting(seen)
        switch scanned.first(where: { _, read in read.values.text(.identifier) == identifier }) {
        case (let item, _)?: return item
        case nil where depth > 0 && !below.isEmpty: return try menuItem(identified: identifier, in: Array(below), seen: seen.union(below), depth: depth - 1)
        case nil: throw .absent
        }
    }

    // --- [WINDOWS]

    func window(_ id: CGWindowID) throws(WindowServerError) -> AXUIElement? {
        switch windows.element(for: id) {
        case let cached?: return cached
        case nil:
            let found: AXUIElement? =
                switch try application.windows().first(where: { element in timed(element).drawingWindowID == id }) {
                case let listed?: listed
                case nil: try hiddenWindow(id)
                }
            return try found.map { element throws(WindowServerError) in
                try windows.store(element, for: id)
                return element
            }
        }
    }

    private func hiddenWindow(_ id: CGWindowID) throws(WindowServerError) -> AXUIElement? {
        let (search, started) = (policy.hiddenWindowSearch, currentInstant())
        switch state.withLock({ held in held.live?.hidden.lookup(id, at: started) }) {
        case .known(let number)?: return AXUIElement.remote(number, of: pid)
        case .resting?, nil: return nil
        case .unknown(let first)?:
            let walked = try HiddenWindows.walk(for: id, from: first, limit: search.limit) { number, found throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                return answer(of: number, within: search.duration - started.duration(to: currentInstant()), besides: found)
            }
            state.withLock { held in held.live?.hidden.record(walked, for: id, retryingAt: currentInstant().advanced(by: search.rest)) }
            return walked.found[id].flatMap { number in AXUIElement.remote(number, of: pid) }
        }
    }

    private func answer(of number: UInt64, within left: Duration, besides found: [CGWindowID: UInt64]) -> HiddenWindows.Answer {
        switch (left > .zero, AXUIElement.remote(number, of: pid)) {
        case (false, _), (_, nil): return .silence
        case (true, let element?):
            _ = bounded(element, within: left)
            return switch element.drawingWindow {
            case (.cannotComplete, _): .silence
            case (_, let window?): found[window] == nil && element.role == .window ? .window(window) : .part
            case (_, nil): .nothing
            }
        }
    }

    fileprivate func read<Value>(_ element: AXUIElement, for id: CGWindowID, _ body: (AXUIElement) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
        do throws(WindowServerError) { return try body(timed(element)) } catch {
            switch error {
            case .notOpen:
                windows.remove(id)
                state.withLock { held in held.live?.hidden.forget(id) }
            default: ()
            }
            throw error
        }
    }

    func tabBars(of listed: Set<CGWindowID>) -> [CGWindowID: TabGroups<AXElementHandle>.Bar] { state.withLock { held in held.live?.tabs.bars(of: listed) } ?? [:] }

    func settleTabs(_ read: [CGWindowID: TabGroups<AXElementHandle>.Bar], of listed: Set<CGWindowID>) -> [Set<CGWindowID>] { state.withLock { held in held.live?.tabs.settle(read, of: listed) } ?? [] }

    // --- [NOTIFICATIONS]

    package func notifications(
        for events: [NSAccessibility.Notification], on element: AXUIElement? = nil
    ) async throws(WindowServerError) -> some AsyncSequence<AccessibilityNotification, Never> & Sendable {
        let (notices, continuation) = AsyncStream.makeStream(of: AccessibilityNotification.self)
        let id = UUID()
        state.withLock { held in held.live?.observers[id] = .starting }
        continuation.onTermination = { [weak self] _ in self?.state.withLock { held in held.endObservation(id) }?() }
        try await perform { [self] () throws(WindowServerError) in
            let detach = try AXObserverSession(pid: pid) { element, name, fields in continuation.yield(AccessibilityNotification(name: name, element: element, fields: fields)) }.register(
                events, on: timed(element ?? application))
            let finish: @Sendable () -> Void = {
                detach()
                continuation.finish()
            }
            state.withLock { held in held.observe(id, until: finish) }?()
        }
        return notices.map { [weak self, windows] notice in
            var notice = notice
            notice.window = await Self.window(of: notice, known: windows, through: self)
            return notice
        }
    }

    private static func window(of notice: AccessibilityNotification, known windows: AXWindowIdentityCache, through worker: ProcessAXWorker?) async -> Result<CGWindowID?, WindowServerError> {
        let isCreated = notice.name == .windowCreated
        return switch (notice.name, windows.id(of: notice.element), worker) {
        case (.uiElementDestroyed, _, _): .success(windows.remove(notice.element))
        case (_, let cached?, _): .success(cached)
        case (_, nil, nil): .failure(WindowServerError.cancelled)
        case (_, nil, let worker?):
            await Result { () async throws(WindowServerError) in
                try await worker.access(notice.element) { target throws(WindowServerError) in
                    try target.drawingWindowID.map { id throws(WindowServerError) in try isCreated ? windows.store(target, for: id) : id }
                }
            }
        }
    }
}

package struct AXWindowAccess: Sendable {
    package let frame: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> CGRect?
    package let role: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> NSAccessibility.Role?
    package let isSettable: @Sendable (NSAccessibility.Attribute, CGWindowID, pid_t) throws(WindowServerError) -> Bool
    package let writeFrameAttribute: @Sendable (NSAccessibility.Attribute, AttributeScalar, CGWindowID, pid_t) throws(WindowServerError) -> Void
    package let enhancedUserInterface: @Sendable (pid_t) throws(WindowServerError) -> Bool
    package let setEnhancedUserInterface: @Sendable (Bool, pid_t) throws(WindowServerError) -> Void
    package let performRaise: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> Void
    package let performSystemMenuAction: @Sendable (SystemWindowAction, CGWindowID, pid_t) throws(WindowServerError) -> Void
    var workers: (@Sendable (pid_t) throws(WindowServerError) -> ProcessAXWorker)?

    package static func live(in service: AccessibilityService) -> Self { hosted(by: service.worker(for:), target: nil) }

    package static func targeted(_ element: AXUIElement, windowID: CGWindowID, through worker: ProcessAXWorker) -> Self {
        hosted(
            by: { requested throws(WindowServerError) in
                switch requested {
                case worker.pid: worker
                default: throw WindowServerError.noSuchProcess
                }
            }, target: (element, windowID))
    }

    private static func hosted(by workers: @escaping @Sendable (pid_t) throws(WindowServerError) -> ProcessAXWorker, target: (element: AXUIElement, id: CGWindowID)?) -> Self {
        @Sendable func run<Value: Sendable>(_ pid: pid_t, _ body: @escaping @Sendable (ProcessAXWorker) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
            let worker = try workers(pid)
            return try worker.performSync { () throws(WindowServerError) -> Value in try body(worker) }.get()
        }
        @Sendable func read<Value: Sendable>(_ id: CGWindowID, _ pid: pid_t, _ body: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value? {
            try run(pid) { worker throws(WindowServerError) -> Value? in
                let element: AXUIElement? =
                    switch target {
                    case let target?: target.id == id ? target.element : nil
                    case nil: try worker.window(id)
                    }
                return try element.map { element throws(WindowServerError) in try worker.read(element, for: id, body) }
            }
        }
        @Sendable func existing(_ id: CGWindowID, _ pid: pid_t, _ body: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Void) throws(WindowServerError) {
            switch try read(id, pid, body) {
            case .some: ()
            case nil: throw WindowServerError.absent
            }
        }
        return Self(
            frame: { id, pid throws(WindowServerError) in
                try read(id, pid) { window throws(WindowServerError) -> CGRect? in
                    let read = try window.attributes([.position, .size]).answered()
                    let (origin, size) = try (read.value(.position)?.point, read.value(.size)?.size)
                    return origin.flatMap { origin in size.map { size in CGRect(origin: origin, size: size) } }
                }.flatMap(\.self)
            },
            role: { id, pid throws(WindowServerError) in
                try read(id, pid) { window throws(WindowServerError) in try window.value(.role)?.text.map(NSAccessibility.Role.init(rawValue:)) }.flatMap(\.self)
            }, isSettable: { attribute, id, pid throws(WindowServerError) in try read(id, pid) { window throws(WindowServerError) in try window.isSettable(attribute) } ?? false },
            writeFrameAttribute: { attribute, value, id, pid throws(WindowServerError) in
                try existing(id, pid) { window throws(WindowServerError) in
                    let encoded: CFTypeRef? =
                        switch (attribute, value) {
                        case (_, .bool(let flag)): flag as NSNumber
                        case (.position, .rect(let frame)): AXValue.encode(frame.origin)
                        case (.size, .rect(let frame)): AXValue.encode(frame.size)
                        case (_, .number), (_, .text), (_, .date), (_, .rect): nil
                        }
                    switch encoded {
                    case let encoded?: try window.writeAttribute(attribute, value: encoded).check(process: pid)
                    case nil: throw WindowServerError.invalidValue(value)
                    }
                }
            }, enhancedUserInterface: { pid throws(WindowServerError) in try run(pid) { worker throws(WindowServerError) in try worker.application.value(.enhancedUserInterface)?.bool ?? false } },
            setEnhancedUserInterface: { enabled, pid throws(WindowServerError) in
                try run(pid) { worker throws(WindowServerError) in try worker.application.writeAttribute(.enhancedUserInterface, value: enabled as NSNumber).check(process: pid, call: .action) }
            }, performRaise: { id, pid throws(WindowServerError) in try existing(id, pid) { window throws(WindowServerError) in try window.performAction(.raise).check(process: pid, call: .action) } },
            performSystemMenuAction: { action, id, pid throws(WindowServerError) in
                let (direct, selector) = action.route
                try existing(id, pid) { window throws(WindowServerError) in
                    let answer = try run(pid) { worker throws(WindowServerError) in direct?.perform(on: window, timing: worker.timed) ?? .actionUnsupported }
                    let settled: AXError =
                        switch selector {
                        case let selector? where answer.isAbsent: try run(pid) { worker throws(WindowServerError) in try worker.menuItem(selector).performAction(.press) }
                        case .some, nil: answer
                        }
                    try settled.check(process: pid, call: .action)
                }
            }, workers: workers)
    }

    package func perform<Value: Sendable>(
        pid: pid_t, priority: AccessibilityService.Priority = .high, ignoringCircuit: Bool = false, operation: @escaping @Sendable () throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        switch workers {
        case let workers?: try await workers(pid).perform(priority: priority, ignoringCircuit: ignoringCircuit, operation: operation)
        case nil: try operation()
        }
    }
}
