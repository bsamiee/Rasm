private import Algorithms
private import AsyncAlgorithms
private import CasePaths
internal import Concurrency
public import CoreHID
private import DequeModule
private import Encoding
public import Foundation
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection {
    public protocol Setting: Hashable, Sendable {}

    public struct Target: Hashable, Sendable {
        public let connectionID: Tagged<HIDConnection, UUID>
        public let address: UInt8?
        public let position: UInt8?
        let isOccupant: Bool
        var slotPosition: UInt8? { isOccupant ? position : nil }
        let generation: UUID

        init(endpoint id: Tagged<HIDConnection, UUID>, address: UInt8? = nil, position: UInt8? = nil, isOccupant: Bool = false) {
            (connectionID, self.address, self.position, self.isOccupant, generation) = (id, address, position, isOccupant, UUID())
        }
    }

    public struct Submission: Sendable {
        public enum Operation: Sendable {
            case send
            case exchange
            case query
            case edit
            case restore
        }

        public let target: Target
        public let operation: Operation
        public let report: HIDReport
        public let completedAt: ContinuousClock.Instant
    }

    public struct Write: Sendable {
        public enum Storage: Hashable, Sendable {
            case temporary
            case persistent
            case sector(UInt16)
        }

        public let request: HIDReport
        public let target: Target
        public let fields: [any Setting]
        public let storage: Storage?
        public let submission: Result<Submission, DeviceError>
        public let acknowledgment: Result<HIDReport, DeviceError>?
    }

    public enum Edit<Value: Sendable, Request: Sendable>: Sendable {
        case unchanged(Value)
        case attempted(prior: Value, requested: Request, writes: [Write], stopped: DeviceError?, readback: Result<Value, DeviceError>)
    }

    protocol Observation: Sendable {
        var target: Target { get }

        func reread(on transaction: Transaction) async throws(DeviceError) -> Self
    }

    struct Transport: Sendable {
        let send: @Sendable (HIDReport, @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) -> Void
        let report: @Sendable (HIDReportType, HIDReportID?, @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) -> Data
        let update: @Sendable (Update, @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) -> Outcome
    }

    struct Purpose: Sendable {
        static let query = Self(operation: .query)

        var operation: Submission.Operation
        var fields: [any Setting] = []
        var storage: Write.Storage?
        var claim: UUID?
    }

    struct Step: Sendable {
        let perform: @Sendable (Transaction) async throws(DeviceError) -> Void

        static func report(_ request: HIDReport, fields: [any Setting]) -> Self {
            Self { transaction async throws(DeviceError) in _ = try await transaction.submit(request, for: Purpose(operation: .edit, fields: fields)) }
        }
    }

    final class RequestQueue: Sendable {
        struct Wait: Sendable {
            let targets: Set<Target>
            let isRestoring: Bool
            let fail: @Sendable (DeviceError) -> Void
        }

        private struct State: Sendable {
            private(set) var waits: [ObjectIdentifier: Wait] = [:]
            private var waiters: [Target: Set<ObjectIdentifier>] = [:]
            private var order = Deque<UUID>()
            private var queued: [UUID: (isRestoring: Bool, ready: Deferred<Void, DeviceError>)] = [:]
            var owner: (id: UUID, drained: Deferred<Void, Never>, isStalled: Bool)?

            func waits(on targets: Set<Target>) -> [Wait] { Set(targets.flatMap { target in waiters[target] ?? [] }).compactMap { id in waits[id] } }

            mutating func insert(_ wait: Wait, id: ObjectIdentifier) {
                waits[id] = wait
                wait.targets.forEach { target in waiters[target, default: []].insert(id) }
            }

            mutating func remove(_ id: ObjectIdentifier) {
                let targets = waits.removeValue(forKey: id)?.targets ?? []
                targets.forEach { target in
                    let remaining = waiters[target]?.subtracting([id]) ?? []
                    waiters[target] = remaining.isEmpty ? nil : remaining
                }
            }

            mutating func enqueue(_ transaction: Transaction) -> Deferred<Void, DeviceError> {
                let ready = Deferred<Void, DeviceError>()
                order.append(transaction.id)
                queued[transaction.id] = (transaction.isRestoring, ready)
                return ready
            }

            mutating func next() -> (id: UUID, ready: Deferred<Void, DeviceError>)? {
                while let id = order.popFirst() {
                    switch queued.removeValue(forKey: id) {
                    case let transaction?: return (id, transaction.ready)
                    case nil: continue
                    }
                }
                return nil
            }

            mutating func withdraw(_ id: UUID) {
                queued[id] = nil
                order = order.count > 2 * queued.count ? Deque(order.filter { id in queued[id] != nil }) : order
            }

            mutating func stall() -> [Deferred<Void, DeviceError>] {
                owner?.isStalled = true
                let refused = queued.filter { !$0.value.isRestoring }
                queued = queued.filter { $0.value.isRestoring }
                return refused.values.map(\.ready)
            }
        }

        private let watch: HIDDiscovery.Watch
        private let state = Mutex(State())

        init(_ watch: HIDDiscovery.Watch) { self.watch = watch }

        func bounded<Value: Sendable>(
            _ completion: Deferred<Value, DeviceError>, for targets: Set<Target> = [], restoring: Bool = false, until limit: ContinuousClock.Instant,
            expiring expiry: Result<Value, DeviceError> = .failure(.deadline), checking check: () throws(DeviceError) -> Void = {}
        ) async throws(DeviceError) -> Value {
            let id = ObjectIdentifier(completion)
            let wait = Wait(targets: targets, isRestoring: restoring) { completion.resolve(with: .failure($0)) }
            state.withLock { $0.insert(wait, id: id) }
            defer { state.withLock { $0.remove(id) } }
            return try await withTaskCancellationHandler { () async throws(DeviceError) in
                switch completion.result {
                case let settled?: return try settled.get()
                case nil: do throws(DeviceError) { try check() } catch { completion.resolve(with: .failure(error)) }
                }
                let timer =
                    completion.isResolved
                    ? nil
                    : Task { [watch] in
                        do { try await watch.sleep(limit) } catch { return }
                        completion.resolve(with: expiry)
                    }
                defer { timer?.cancel() }
                return try await completion.wait().get()
            } onCancel: {
                completion.resolve(with: .failure(.cancelled))
            }
        }

        func enter(_ transaction: Transaction) async throws(DeviceError) {
            let ready = try state.withLock { state throws(DeviceError) -> Deferred<Void, DeviceError> in
                try DeviceError.require(state.owner?.isStalled != true || transaction.isRestoring, .busy)
                switch state.owner {
                case nil:
                    state.owner = (transaction.id, Deferred(), false)
                    let ready = Deferred<Void, DeviceError>()
                    ready.resolve()
                    return ready
                case .some: return state.enqueue(transaction)
                }
            }
            try await transaction.wait(ready)
        }

        func leave(_ transaction: Transaction) {
            switch transaction.activeCall {
            case let call?:
                state.withLock { $0.stall() }.forEach { ready in ready.resolve(with: .failure(.busy)) }
                call.cancel()
                Task { [id = transaction.id] in
                    await call.value
                    release(id)
                }
            case nil: release(transaction.id)
            }
        }

        private func release(_ id: UUID) {
            let (next, drained) = state.withLock { state -> (Deferred<Void, DeviceError>?, Deferred<Void, Never>?) in
                switch state.owner {
                case let owner? where owner.id == id:
                    let next = state.next()
                    state.owner = next.map { ($0.id, owner.drained, false) }
                    return (next?.ready, next == nil ? owner.drained : nil)
                default:
                    state.withdraw(id)
                    return (nil, nil)
                }
            }
            next?.resolve()
            drained?.resolve()
        }

        func interrupt(_ error: DeviceError, where isInterrupted: (Wait) -> Bool) -> @Sendable () -> Void {
            let interrupted = state.withLock { $0.waits.values.filter(isInterrupted) }
            return { interrupted.forEach { $0.fail(error) } }
        }

        func interrupt(_ error: DeviceError, of targets: Set<Target>) {
            let interrupted = targets.isEmpty ? [] : state.withLock { $0.waits(on: targets) }
            interrupted.forEach { wait in wait.fail(error) }
        }

        func drain() async { _ = await state.withLock { $0.owner?.drained }?.wait() }
    }

    final class Transaction: Sendable {
        private struct Log: Sendable {
            enum Handoff: Sendable {
                case pending
                case held
                case completed
            }

            var writes: [Write] = []
            var handoff = Handoff.pending
            var activeCall: Task<Void, Never>?
        }

        fileprivate let id = UUID()
        let connection: HIDConnection
        let target: Target
        let deadline: ContinuousClock.Instant
        let isRestoring: Bool
        private let log = Mutex(Log())

        fileprivate init(_ connection: HIDConnection, _ target: Target, until deadline: ContinuousClock.Instant, restoring: Bool) {
            (self.connection, self.target, self.deadline, isRestoring) = (connection, target, deadline, restoring)
        }

        fileprivate var writes: [Write] { log.withLock(\.writes) }
        fileprivate var activeCall: Task<Void, Never>? { log.withLock(\.activeCall) }

        func with<Value: Sendable>(on subject: Target? = nil, _ body: (inout State) throws(DeviceError) -> Value) throws(DeviceError) -> Value {
            try authorized(on: subject) { _, state throws(DeviceError) in
                try DeviceError.require(connection.watch.now() < deadline, .deadline)
                return try body(&state)
            }
        }

        private func authorized<Value: Sendable>(on subject: Target?, _ body: (inout HIDDiscovery.Registry.State, inout State) throws(DeviceError) -> Value) throws(DeviceError) -> Value {
            try DeviceError.checkCancellation()
            return try connection.watch.registry.state.withLock { registry throws(DeviceError) in
                try connection.confirm(in: registry)
                return try connection.state.withLock { state throws(DeviceError) in
                    try (isRestoring ? state.suspended : state.stopped ?? state.suspended)?.raise()
                    try DeviceError.require(state.accepts(target) && subject.map { $0 == target || state.accepts($0) } != false, .staleTarget)
                    return try body(&registry, &state)
                }
            }
        }

        fileprivate func wait<Value: Sendable>(
            _ result: Deferred<Value, DeviceError>, on subject: Target? = nil, until limit: ContinuousClock.Instant? = nil, expiring expiry: Result<Value, DeviceError> = .failure(.deadline),
            starting start: () -> Void = {}
        ) async throws(DeviceError) -> Value {
            try await connection.queue.bounded(result, for: Set([target, subject].compacted()), restoring: isRestoring, until: limit ?? deadline, expiring: expiry) { () throws(DeviceError) in
                try with(on: subject) { _ in () }
                start()
            }
        }

        // --- [CALLS]

        private func call<Value: Sendable>(
            to subject: Target? = nil, reserving records: [Reservation] = [],
            admitting admit: @escaping @Sendable (inout HIDDiscovery.Registry.State, inout State) throws(DeviceError) -> Void = { _, _ in },
            _ body: @escaping @Sendable (Transport, @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) -> Value
        ) async throws(DeviceError) -> Value {
            func pendingArrivals() throws(DeviceError) -> Deferred<Void, DeviceError>? {
                try with(on: subject) { state in
                    state.capture.waiting = state.transport == nil || state.capture.isIdle(on: connection) ? nil : Deferred<Void, DeviceError>()
                    return state.capture.waiting
                }
            }
            func nextTransport() async throws(DeviceError) -> Transport? {
                while let arrivals = try pendingArrivals() { try await wait(arrivals, on: subject) }
                return try with(on: subject) { $0.transport }
            }
            try log.withLock { log throws(DeviceError) in
                log.handoff = .pending
                try DeviceError.require(log.activeCall == nil, .busy)
            }
            while let transport = try await nextTransport() {
                let result = Deferred<Value, DeviceError>()
                let accepts = try records.isEmpty ? nil : connection.watch.registry.state.withLock(\.replies).admission(for: records)
                let handoff: @Sendable () throws(DeviceError) -> Duration = { [self] () throws(DeviceError) in
                    try authorized(on: subject) { registry, state throws(DeviceError) in
                        try log.withLock { log throws(DeviceError) in
                            try DeviceError.require(log.handoff == .pending, .busy)
                            let ready = state.capture.isIdle(on: connection) && accepts?(registry.replies) != false
                            let remaining = connection.watch.now().duration(to: deadline)
                            try DeviceError.require(!result.isResolved && !Task.isCancelled, .cancelled)
                            try DeviceError.require(remaining > .zero, .deadline)
                            log.handoff = ready ? .pending : .held
                            try DeviceError.require(ready, .busy)
                            try admit(&registry, &state)
                            registry.replies.reserve(records, at: connection.watch.registry.admissions.wrappingAdd(1, ordering: .sequentiallyConsistent).newValue)
                            log.handoff = .completed
                            return remaining
                        }
                    }
                }
                do throws(DeviceError) {
                    return try await wait(result, on: subject) {
                        log.withLock { log in
                            log.activeCall = Task {
                                let outcome = await Result { () async throws(DeviceError) in
                                    let value = try await body(transport, handoff)
                                    try DeviceError.require(connection.watch.now() < deadline, .deadline)
                                    return value
                                }
                                self.log.withLock { $0.activeCall = nil }
                                result.resolve(with: outcome)
                            }
                        }
                    }
                } catch .busy where log.withLock({ $0.handoff == .held }) { log.withLock { $0.handoff = .pending } }
            }
            throw .closed
        }

        func report(_ type: HIDReportType, id: HIDReportID?, on subject: Target? = nil) async throws(DeviceError) -> (report: HIDReport, reservation: Reservation?) {
            let descriptor = try with(on: subject) { $0.descriptor }
            try DeviceError.require(descriptor.wireLength(type, id: id) != nil, .unsupportedReport)
            let candidates = Mutex<[Route: [UUID: Reservation]]>([:])
            let snapshot: @Sendable (inout HIDDiscovery.Registry.State, inout State) -> Void = { registry, _ in candidates.withLock { $0 = registry.replies } }
            let bytes = try await call(to: subject, admitting: snapshot) { transport, admit async throws(DeviceError) in try await transport.report(type, id, admit) }
            let report = try HIDReport(type: type, id: id, wireBytes: bytes)
            try descriptor.require(report)
            let candidate = candidates.withLock(\.self).candidate(for: report, on: .control, from: Origin(connection, descriptor))
            let (reservation, expired) = try authorized(on: subject) { registry, state in
                let expired = state.session?.receive(report, at: state.endpoint).expired ?? []
                state.revoke(expired)
                return (registry.replies.settle(candidate), expired)
            }
            connection.interrupt(expired)
            return (report, reservation)
        }

        fileprivate func update(_ step: Update) async throws(DeviceError) -> Outcome {
            let elements = try with { $0.elementsByID }
            switch connection.refusal(of: step, using: elements) {
            case let refusal?: return .failed(refusal)
            case nil:
                do throws(DeviceError) {
                    let outcome = try await call { transport, admit async throws(DeviceError) in try await transport.update(step, admit) }
                    return try authorized(on: nil) { _, _ in outcome }
                } catch where log.withLock({ $0.handoff == .completed }) { return .uncertain(error) }
            }
        }

        // --- [EXCHANGES]

        func submit(
            _ request: HIDReport, to subject: Target? = nil, for purpose: Purpose = .query, expecting known: [Expectation]? = nil
        ) async throws(DeviceError) -> (submission: Submission, report: HIDReport?, event: Event?) {
            let (subject, descriptor, registry) = (subject ?? target, connection.descriptor, connection.watch.registry)
            let expected = try DeviceError.require(known == nil ? connection.state.withLock(\.session)?.replies(to: request, at: subject) : known, or: .unsupportedReport)
            let (origin, exchange) = (Origin(connection, descriptor), Exchange(target: subject, deadline: deadline))
            let records = expected.map { Reservation(id: UUID(), origin: origin, target: subject, expectation: $0, delivery: .active(exchange)) }
            let operation = isRestoring && purpose.operation == .edit ? .restore : purpose.operation
            try descriptor.require(request)
            try DeviceError.require(request.type != .input, .unsupportedReport)
            let admit: @Sendable (inout HIDDiscovery.Registry.State, inout State) throws(DeviceError) -> Void = { [isRestoring, connection] _, state throws(DeviceError) in
                let inputs = expected.lazy.filter(\.awaitsInput).flatMap(\.alternatives)
                try DeviceError.require(connection.attachment.key.isCollection || inputs.allSatisfy { state.capture.selection?.contains($0.id) == true }, .unsupportedRoute)
                try state.admit(request, for: purpose, to: subject, restoring: isRestoring)
            }
            let sent = await Result { () async throws(DeviceError) in
                try await call(to: subject, reserving: records, admitting: admit) { transport, admit async throws(DeviceError) in
                    try await transport.send(request, admit)
                    return Submission(target: subject, operation: operation, report: request, completedAt: self.connection.watch.now())
                }
            }
            try DeviceError.require(log.withLock { $0.handoff == .completed }, sent.failure ?? .closed)
            let answer = await self.answer(to: exchange, expecting: expected, after: sent)
            let write = Write(
                request: request, target: subject, fields: purpose.fields, storage: purpose.storage, submission: sent.mapError { $0.isUnresolved ? .unanswered : $0 },
                acknowledgment: answer?.map(\.report))
            connection.state.withLock { $0.lastWrite = write }
            log.withLock { $0.writes += purpose.operation == .edit ? [write] : [] }
            registry.state.withLock { $0.replies.finish(records, refused: sent.failure?.isUnresolved == false) }
            let failure = sent.failure ?? answer?.failure ?? DeviceError.failure { () throws(DeviceError) in try authorized(on: subject) { _, _ in () } }
            try failure.map { DeviceError.transaction(write, cause: $0) }?.raise()
            let received = try answer?.get()
            return try (sent.get(), received?.report, received?.event)
        }

        private func answer(to exchange: Exchange, expecting expected: [Expectation], after sent: Result<Submission, DeviceError>) async -> Result<(report: HIDReport, event: Event?), DeviceError>? {
            let input: Result<(report: HIDReport, event: Event?), DeviceError>? =
                switch (expected.contains(where: \.awaitsInput), sent) {
                case (false, _): nil
                case (true, .success): await Result { () async throws(DeviceError) in try await wait(exchange.answer, on: exchange.target) }
                case (true, .failure): exchange.answer.result ?? .failure(.unanswered)
                }
            return switch (sent, input, expected.lazy.compactMap(\.delay).first) {
            case (.success(let submission), nil, let delay?), (.success(let submission), .success?, let delay?):
                await Result { () async throws(DeviceError) in try await control(submission.report, after: delay, for: exchange) }
            default: input
            }
        }

        private func control(_ request: HIDReport, after delay: Duration, for exchange: Exchange) async throws(DeviceError) -> (report: HIDReport, event: Event?) {
            let interval = connection.attachment.reference[case: \.reportCollection]?.responseDelay ?? delay
            let wake = connection.watch.now().advanced(by: max(.zero, interval))
            try DeviceError.require(wake < deadline, .deadline)
            try await wait(Deferred<Void, DeviceError>(), on: exchange.target, until: wake, expiring: .success(()))
            let (reply, reservation) = try await report(.feature, id: request.id, on: exchange.target)
            let expectation = try DeviceError.require(reservation?.exchange?.answer === exchange.answer ? reservation?.expectation : nil, or: .unexpectedReply(reply))
            return (try expectation.outcome(reply).get(), nil)
        }

        func query(_ request: HIDReport) async throws(DeviceError) -> HIDReport { try DeviceError.require(try await submit(request).report, or: .unanswered) }

        fileprivate func replies(to request: HIDReport, isExplicit: Bool) async throws(DeviceError) -> [Expectation] {
            try await with { $0.session }?.authorize(request, isExplicit: isExplicit, on: self)
            return try with { $0.session }?.replies(to: request, at: target) ?? Expectation.unknown
        }
    }
}

extension HIDConnection.Observation {
    func difference<Field: Equatable>(_ requested: Field?, expecting prior: Self, _ field: (Self) -> Field?) throws(DeviceError) -> Field? {
        try requested.flatMap { value throws(DeviceError) -> Field? in
            let live = field(self)
            try DeviceError.require(live == field(prior), .conflict)
            return value == live ? nil : value
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection {
    func transaction<Value: Sendable>(
        to target: Target, until deadline: ContinuousClock.Instant, restoring: Bool = false, _ body: @Sendable (Transaction) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        try DeviceError.checkCancellation()
        let transaction = Transaction(self, target, until: deadline, restoring: restoring)
        defer { queue.leave(transaction) }
        try await queue.enter(transaction)
        try transaction.with { _ in () }
        return try await body(transaction)
    }

    public func send(_ report: HIDReport, to target: Target? = nil, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Submission {
        try await transaction(to: target ?? self.target, until: deadline) { transaction async throws(DeviceError) in
            let replies = try await transaction.replies(to: report, isExplicit: target != nil)
            return try await transaction.submit(report, for: Purpose(operation: .send), expecting: replies.map(\.observation)).submission
        }
    }

    public func report(_ type: HIDReportType, id: HIDReportID?, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDReport {
        try await transaction(to: target, until: deadline) { transaction async throws(DeviceError) in try await transaction.report(type, id: id).report }
    }

    public func exchange(_ report: HIDReport, to target: Target? = nil, matching replies: [HIDReport.Reply], until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Event {
        try await transaction(to: target ?? self.target, until: deadline) { transaction async throws(DeviceError) in
            let (responses, errors) = replies.partitioned { $0.role == .error }
            try DeviceError.require(replies.allSatisfy(\.isFramed), .unsupportedReport)
            try DeviceError.require(!responses.isEmpty && !errors.contains { responses.contains(where: $0.intersects) }, .ambiguousReply)
            let known = try await transaction.replies(to: report, isExplicit: target != nil)
            try DeviceError.require(known.contains { $0.path == .interrupt }, .unsupportedRoute)
            let descriptor = self.descriptor
            try DeviceError.require(replies.allSatisfy { descriptor.wireLength(.input, id: $0.id) == $0.length }, .unsupportedReport)
            let selected = try known.filter { reply in
                reply.path == .interrupt && (reply.alternatives.isEmpty || reply.alternatives.contains { pattern in replies.contains(where: pattern.intersects) })
            }.map { reply throws(DeviceError) in try reply.selecting(replies) }
            try DeviceError.require(selected.count == 1, .ambiguousReply)
            let expected = selected + known.filter { prior in !prior.alternatives.isEmpty && !selected.contains(where: prior.repeats) }.map(\.observation)
            return try DeviceError.require(try await transaction.submit(report, for: Purpose(operation: .exchange), expecting: expected).event, or: .unanswered)
        }
    }

    public func update(_ steps: [Update], until deadline: ContinuousClock.Instant) async -> [Outcome] {
        do throws(DeviceError) {
            return try await transaction(to: target, until: deadline) { transaction async throws(DeviceError) in
                let updates = steps.async.reductions(Outcome?.none) { previous, step in
                    do throws(DeviceError) { return previous?.interruption == nil ? try await transaction.update(step) : nil } catch { return .skipped(error) }
                }
                let results = await Array(updates.prefix { $0 != nil }.compacted())
                return results + repeatElement(.skipped(results.last?.interruption ?? .cancelled), count: steps.count - results.count)
            }
        } catch { return steps.map { _ in .skipped(error) } }
    }

    fileprivate func refusal(of step: Update, using index: [Element.ID: Element]) -> DeviceError? {
        switch step {
        case _ where attachment.key.isCollection: return .unsupportedRoute
        case .read(let ids, _): return ids.isEmpty ? .unsupportedReport : ids.allSatisfy { index[$0] != nil } ? nil : .staleTarget
        case .write(let bytes):
            let written = bytes.keys.compactMap { index[$0] }
            return switch (written.count == bytes.count, written.first) {
            case (false, _): .staleTarget
            case (true, let first?) where first.type != .input && written.allSatisfy { $0.shares(first) && $0.holds(bytes[$0.id]) }: nil
            case (true, _): .unsupportedReport
            }
        }
    }

    func edit<Value: Observation, Request: Sendable>(
        _ request: Request, of target: Target, expecting prior: Value, until deadline: ContinuousClock.Instant, planning plan: @Sendable (Value, Transaction) async throws(DeviceError) -> [Step]
    ) async throws(DeviceError) -> Edit<Value, Request> {
        try DeviceError.require(prior.target == target, .staleTarget)
        return try await edit(request, of: target, until: deadline, reading: { transaction async throws(DeviceError) in try await prior.reread(on: transaction) }, planning: plan)
    }

    func edit<Value: Sendable, Request: Sendable>(
        _ request: Request, of target: Target, until deadline: ContinuousClock.Instant, reading read: @Sendable (Transaction) async throws(DeviceError) -> Value,
        planning plan: @Sendable (Value, Transaction) async throws(DeviceError) -> [Step]
    ) async throws(DeviceError) -> Edit<Value, Request> {
        try await transaction(to: target, until: deadline) { transaction async throws(DeviceError) in
            let prior = try await read(transaction)
            let interruption = await DeviceError.failure { () async throws(DeviceError) in
                let steps = try await plan(prior, transaction)
                let verification = Step { transaction async throws(DeviceError) in try await transaction.verifyOccupant(target) }
                let completion = Step { _ throws(DeviceError) in try DeviceError.checkCancellation() }
                let checked = steps.isEmpty ? [] : [verification] + steps + [completion]
                try await checked.async.forEach { step async throws(DeviceError) in try await step.perform(transaction) }
            }
            let stopped = interruption?.stage
            let writes = transaction.writes
            return switch (writes.first, stopped) {
            case (nil, let failure?): throw failure
            case (nil, nil): .unchanged(prior)
            case (.some, _):
                .attempted(
                    prior: prior, requested: request, writes: writes, stopped: stopped,
                    readback: stopped == .deadline ? .failure(.deadline) : await Result { () async throws(DeviceError) in try await read(transaction) })
            }
        }
    }
}

extension HIDConnection.Element {
    fileprivate func shares(_ other: Self) -> Bool { type == other.type && reportID == other.reportID }
    fileprivate func holds(_ bytes: Data?) -> Bool { reportSize > 0 && bytes?.count == (Int(reportSize) - 1) / UInt8.bitWidth + 1 }
}

extension HIDConnection.Outcome {
    fileprivate var interruption: DeviceError? {
        switch self {
        case .uncertain(let cause), .skipped(let cause): cause
        case .values, .written, .missing, .failed: nil
        }
    }
}
