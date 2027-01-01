private import Algorithms
private import AsyncAlgorithms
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

        func reread(on turn: Turn) async throws(DeviceError) -> Self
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
        let perform: @Sendable (Turn) async throws(DeviceError) -> Void

        static func report(_ request: HIDReport, fields: [any Setting]) -> Self {
            Self { turn async throws(DeviceError) in _ = try await turn.submit(request, for: Purpose(operation: .edit, fields: fields)) }
        }
    }

    final class RequestQueue: Sendable {
        struct Wait: Sendable {
            let target: Target?
            let subject: Target?
            let restoring: Bool
            let fail: @Sendable (DeviceError) -> Void
        }

        private struct State: Sendable {
            var waits: [ObjectIdentifier: Wait] = [:]
            var owner: (id: UUID, drained: Deferred<Void, Never>, stalled: Bool)?
            var queued = Deque<(id: UUID, restoring: Bool, ready: Deferred<Void, DeviceError>)>()
        }

        private let watch: HIDDiscovery.Watch
        private let state = Mutex(State())

        init(_ watch: HIDDiscovery.Watch) { self.watch = watch }

        var isStalled: Bool { state.withLock { $0.owner?.stalled == true } }

        func bounded<Value: Sendable>(
            _ completion: Deferred<Value, DeviceError>, for target: Target? = nil, on subject: Target? = nil, restoring: Bool = false, until limit: ContinuousClock.Instant,
            expiring expiry: Result<Value, DeviceError> = .failure(.deadline), checking check: () throws(DeviceError) -> Void = {}
        ) async throws(DeviceError) -> Value {
            switch completion.result {
            case let outcome?: return try outcome.get()
            case nil: try DeviceError.checkCancellation()
            }
            let id = ObjectIdentifier(completion)
            let wait = Wait(target: target, subject: subject, restoring: restoring) { completion.resolve(with: .failure($0)) }
            state.withLock { $0.waits[id] = wait }
            defer { state.withLock { $0.waits[id] = nil } }
            return try await withTaskCancellationHandler { () async throws(DeviceError) in
                do throws(DeviceError) { try check() } catch { completion.resolve(with: .failure(error)) }
                switch completion.result {
                case let outcome?: return try outcome.get()
                case nil: break
                }
                let timer = Task { [watch] in
                    do { try await watch.sleep(limit) } catch { return }
                    completion.resolve(with: expiry)
                }
                defer { timer.cancel() }
                return try await completion.wait().get()
            } onCancel: {
                completion.resolve(with: .failure(.cancelled))
            }
        }

        func enter(_ turn: Turn) async throws(DeviceError) {
            let ready = try state.withLock { state throws(DeviceError) -> Deferred<Void, DeviceError>? in
                switch state.owner {
                case nil:
                    state.owner = (turn.id, Deferred(), false)
                    return nil
                case let owner? where owner.stalled && !turn.restoring: throw .busy
                case .some:
                    let ready = Deferred<Void, DeviceError>()
                    state.queued.append((turn.id, turn.restoring, ready))
                    return ready
                }
            }
            switch ready {
            case let ready?: try await turn.wait(ready)
            case nil: ()
            }
        }

        func leave(_ turn: Turn) {
            switch turn.activeCall {
            case let call?:
                let refused = state.withLock { state in
                    state.owner?.stalled = true
                    let (ordinary, restoring) = state.queued.partitioned { $0.restoring }
                    state.queued = Deque(restoring)
                    return ordinary
                }
                refused.forEach { $0.ready.resolve(with: .failure(.busy)) }
                call.cancel()
                Task { [id = turn.id] in
                    await call.value
                    release(id)
                }
            case nil: release(turn.id)
            }
        }

        private func release(_ id: UUID) {
            let (next, drained) = state.withLock { state -> (Deferred<Void, DeviceError>?, Deferred<Void, Never>?) in
                switch state.owner {
                case let owner? where owner.id == id:
                    let next = state.queued.popFirst()
                    state.owner = next.map { ($0.id, owner.drained, false) }
                    return (next?.ready, next == nil ? owner.drained : nil)
                default:
                    state.queued.removeAll { $0.id == id }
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

        func drain() async { _ = await state.withLock { $0.owner?.drained }?.wait() }
    }

    final class Turn: Sendable {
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
        let restoring: Bool
        private let log = Mutex(Log())

        fileprivate init(_ connection: HIDConnection, _ target: Target, until deadline: ContinuousClock.Instant, restoring: Bool) {
            (self.connection, self.target, self.deadline, self.restoring) = (connection, target, deadline, restoring)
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
                    try (restoring ? state.suspended : state.stopped ?? state.suspended)?.raise()
                    try DeviceError.require(state.accepts(target) && subject.map { $0 == target || state.accepts($0) } != false, .staleTarget)
                    return try body(&registry, &state)
                }
            }
        }

        fileprivate func wait<Value: Sendable>(
            _ result: Deferred<Value, DeviceError>, on subject: Target? = nil, until limit: ContinuousClock.Instant? = nil, expiring expiry: Result<Value, DeviceError> = .failure(.deadline),
            starting start: () -> Void = {}
        ) async throws(DeviceError) -> Value {
            try await connection.queue.bounded(result, for: target, on: subject, restoring: restoring, until: limit ?? deadline, expiring: expiry) { () throws(DeviceError) in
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
            func nextAttempt() throws(DeviceError) -> (Transport, Deferred<Void, DeviceError>?)? {
                try with(on: subject) { state in
                    state.transport.map { transport in
                        state.capture.waiting = state.capture.arrivals.isIdle ? nil : Deferred<Void, DeviceError>()
                        return (transport, state.capture.waiting)
                    }
                }
            }
            try log.withLock { log throws(DeviceError) in
                log.handoff = .pending
                try DeviceError.require(log.activeCall == nil, .busy)
            }
            while let (transport, waiting) = try nextAttempt() {
                switch waiting {
                case let waiting?:
                    try await wait(waiting, on: subject)
                    continue
                case nil: ()
                }
                let result = Deferred<Value, DeviceError>()
                let accepts = try records.isEmpty ? nil : connection.watch.registry.state.withLock(\.replies).admission(for: records)
                let handoff: @Sendable () throws(DeviceError) -> Duration = { [self] () throws(DeviceError) in
                    try authorized(on: subject) { registry, state throws(DeviceError) in
                        try log.withLock { log throws(DeviceError) in
                            try DeviceError.require(log.handoff == .pending, .busy)
                            let ready = state.capture.arrivals.isIdle && accepts?(registry.replies) != false
                            let remaining = connection.watch.now().duration(to: deadline)
                            try DeviceError.require(!result.isResolved && !Task.isCancelled, .cancelled)
                            try DeviceError.require(remaining > .zero, .deadline)
                            log.handoff = ready ? .pending : .held
                            try DeviceError.require(ready, .busy)
                            try admit(&registry, &state)
                            registry.replies.reserve(records)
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
            case nil: break
            }
            do throws(DeviceError) {
                let outcome = try await call { transport, admit async throws(DeviceError) in try await transport.update(step, admit) }
                return try authorized(on: nil) { _, _ in outcome }
            } catch where log.withLock({ $0.handoff == .completed }) { return .uncertain(error) }
        }

        // --- [EXCHANGES]

        func submit(
            _ request: HIDReport, to subject: Target? = nil, for purpose: Purpose = .query, expecting known: [Expectation]? = nil
        ) async throws(DeviceError) -> (submission: Submission, report: HIDReport?, event: Event?) {
            let (subject, descriptor, registry) = (subject ?? target, connection.descriptor, connection.watch.registry)
            let expected = try DeviceError.require(known == nil ? connection.state.withLock(\.session)?.replies(to: request, at: subject) : known, or: .unsupportedReport)
            let (origin, exchange) = (Origin(connection, descriptor), Exchange(target: subject, deadline: deadline))
            let records = expected.map { Reservation(id: UUID(), origin: origin, target: subject, expectation: $0, delivery: .active(exchange)) }
            let operation = restoring && purpose.operation == .edit ? .restore : purpose.operation
            try descriptor.require(request)
            try DeviceError.require(request.type != .input, .unsupportedReport)
            let admit: @Sendable (inout HIDDiscovery.Registry.State, inout State) throws(DeviceError) -> Void = { [restoring, connection] _, state throws(DeviceError) in
                let inputs = expected.lazy.filter(\.awaitsInput).flatMap(\.alternatives)
                try DeviceError.require(connection.attachment.key.isCollection || inputs.allSatisfy { state.capture.selection?.contains($0.id) == true }, .unsupportedRoute)
                try state.admit(request, for: purpose, to: subject, restoring: restoring)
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
            switch purpose.operation {
            case .edit: log.withLock { $0.writes.append(write) }
            default: break
            }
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
            let wake = connection.watch.now().advanced(by: delay)
            try DeviceError.require(wake < deadline, .deadline)
            switch delay {
            case .zero: ()
            default: try await wait(Deferred<Void, DeviceError>(), on: exchange.target, until: wake, expiring: .success(()))
            }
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
    func turn<Value: Sendable>(
        to target: Target, until deadline: ContinuousClock.Instant, restoring: Bool = false, _ body: @Sendable (Turn) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        try DeviceError.checkCancellation()
        let turn = Turn(self, target, until: deadline, restoring: restoring)
        defer { queue.leave(turn) }
        try await queue.enter(turn)
        try turn.with { _ in () }
        return try await body(turn)
    }

    public func send(_ report: HIDReport, to target: Target? = nil, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Submission {
        try await turn(to: target ?? self.target, until: deadline) { turn async throws(DeviceError) in
            let replies = try await turn.replies(to: report, isExplicit: target != nil)
            return try await turn.submit(report, for: Purpose(operation: .send), expecting: replies.map(\.observation)).submission
        }
    }

    public func report(_ type: HIDReportType, id: HIDReportID?, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDReport {
        try await turn(to: target, until: deadline) { turn async throws(DeviceError) in try await turn.report(type, id: id).report }
    }

    public func exchange(_ report: HIDReport, to target: Target? = nil, matching replies: [HIDReport.Reply], until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Event {
        try await turn(to: target ?? self.target, until: deadline) { turn async throws(DeviceError) in
            let (answers, refusals) = replies.partitioned(by: \.isRefusal)
            try DeviceError.require(replies.allSatisfy(\.isFramed), .unsupportedReport)
            try DeviceError.require(!answers.isEmpty && !refusals.contains { answers.contains(where: $0.intersects) }, .ambiguousReply)
            let known = try await turn.replies(to: report, isExplicit: target != nil)
            try DeviceError.require(known.contains { $0.path == .interrupt }, .unsupportedRoute)
            let descriptor = self.descriptor
            try DeviceError.require(replies.allSatisfy { descriptor.wireLength(.input, id: $0.id) == $0.length }, .unsupportedReport)
            let selected = try known.filter { reply in
                reply.path == .interrupt && (reply.alternatives.isEmpty || reply.alternatives.contains { pattern in replies.contains(where: pattern.intersects) })
            }.map { reply throws(DeviceError) in try reply.selecting(replies) }
            try DeviceError.require(selected.count == 1, .ambiguousReply)
            let expected = selected + known.filter { prior in !prior.alternatives.isEmpty && !selected.contains(where: prior.repeats) }.map(\.observation)
            return try DeviceError.require(try await turn.submit(report, for: Purpose(operation: .exchange), expecting: expected).event, or: .unanswered)
        }
    }

    public func update(_ steps: [Update], until deadline: ContinuousClock.Instant) async -> [Outcome] {
        do throws(DeviceError) {
            return try await turn(to: target, until: deadline) { turn async throws(DeviceError) in
                let updates = steps.async.reductions(Outcome?.none) { previous, step in
                    do throws(DeviceError) { return previous?.interruption == nil ? try await turn.update(step) : nil } catch { return .skipped(error) }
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
            let first = written.first
            let valid =
                first != nil && first?.type != .input
                && written.allSatisfy { element in
                    let width = (Int(element.reportSize) + UInt8.bitWidth - 1) / UInt8.bitWidth
                    return element.type == first?.type && element.reportID == first?.reportID && bytes[element.id]?.count == width
                }
            return written.count != bytes.count ? .staleTarget : valid ? nil : .unsupportedReport
        }
    }

    func edit<Value: Observation, Request: Sendable>(
        _ request: Request, of target: Target, expecting prior: Value, until deadline: ContinuousClock.Instant, planning plan: @Sendable (Value, Turn) async throws(DeviceError) -> [Step]
    ) async throws(DeviceError) -> Edit<Value, Request> {
        try DeviceError.require(prior.target == target, .staleTarget)
        return try await edit(request, of: target, until: deadline, reading: { turn async throws(DeviceError) in try await prior.reread(on: turn) }, planning: plan)
    }

    func edit<Value: Sendable, Request: Sendable>(
        _ request: Request, of target: Target, until deadline: ContinuousClock.Instant, reading read: @Sendable (Turn) async throws(DeviceError) -> Value,
        planning plan: @Sendable (Value, Turn) async throws(DeviceError) -> [Step]
    ) async throws(DeviceError) -> Edit<Value, Request> {
        try await turn(to: target, until: deadline) { turn async throws(DeviceError) in
            let prior = try await read(turn)
            let interruption = await DeviceError.failure { () async throws(DeviceError) in
                let steps = try await plan(prior, turn)
                switch steps.first {
                case nil: ()
                case .some:
                    try await turn.verifyOccupant(target)
                    try await steps.async.forEach { step async throws(DeviceError) in try await step.perform(turn) }
                    try DeviceError.checkCancellation()
                }
            }
            let stopped = interruption?.stage
            let writes = turn.writes
            return switch (writes.first, stopped) {
            case (nil, let failure?): throw failure
            case (nil, nil): .unchanged(prior)
            case (.some, _):
                .attempted(
                    prior: prior, requested: request, writes: writes, stopped: stopped,
                    readback: stopped == .deadline ? .failure(.deadline) : await Result { () async throws(DeviceError) in try await read(turn) })
            }
        }
    }
}

extension HIDConnection.Outcome {
    fileprivate var interruption: DeviceError? {
        switch self {
        case .uncertain(let cause), .skipped(let cause): cause
        case .values, .written, .missing, .failed: nil
        }
    }
}
