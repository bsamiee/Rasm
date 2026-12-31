internal import AsyncAlgorithms
internal import Concurrency
public import CoreHID
private import Encoding
public import Foundation
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection {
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

    public protocol Setting: Hashable, Sendable {}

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

    struct Transport: Sendable {
        let send: @Sendable (HIDReport, @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) -> Void
        let report: @Sendable (HIDReportType, HIDReportID?, @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) -> Data
        let update: @Sendable (Update, @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) -> Outcome
    }

    // --- [PLANS]

    protocol Observation: Sendable {
        var target: Target { get }
        func reread(on turn: Turn) async throws(DeviceError) -> Self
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

    // --- [QUEUE]

    final class RequestQueue: Sendable {
        struct Wait: Sendable {
            let target: Target?
            let restoring: Bool
            let fail: @Sendable (DeviceError) -> Void
        }

        private struct State: Sendable {
            var waits: [UUID: Wait] = [:]
            var tail: Deferred<Void, Never>?
            var isStalled = false
        }

        private let watch: HIDDiscovery.Watch
        private let state = Mutex(State())

        var isStalled: Bool { state.withLock(\.isStalled) }

        init(_ watch: HIDDiscovery.Watch) { self.watch = watch }

        func bounded<Value: Sendable>(
            _ completion: Deferred<Value, DeviceError>, for target: Target? = nil, restoring: Bool = false, isInterruptible: Bool = true, until limit: ContinuousClock.Instant,
            expiring expiry: Result<Value, DeviceError> = .failure(.deadline)
        ) async throws(DeviceError) -> Value {
            let id = UUID()
            let timer = Task { [watch] in
                do { try await watch.sleep(limit) } catch { return }
                completion.resolve(with: expiry)
            }
            state.withLock { $0.waits[id] = isInterruptible ? Wait(target: target, restoring: restoring) { completion.resolve(with: .failure($0)) } : nil }
            defer {
                timer.cancel()
                state.withLock { $0.waits[id] = nil }
            }
            do throws(DeviceError) { return try await completion.value() } catch {
                completion.resolve(with: .failure(error))
                throw error
            }
        }

        func enter(_ turn: Turn, leaving left: Deferred<Void, Never>) async throws(DeviceError) {
            let (ready, done) = (Deferred<Void, DeviceError>(), Deferred<Void, Never>())
            let previous = try state.withLock { state throws(DeviceError) in
                try DeviceError.require(!state.isStalled, .busy)
                defer { state.tail = done }
                return state.tail
            }
            Task {
                _ = await previous?.wait()
                ready.resolve()
                _ = await left.wait()
                await turn.activeCall?.value
                self.state.withLock { $0.isStalled = false }
                done.resolve()
            }
            try await bounded(ready, for: turn.target, restoring: turn.restoring, until: turn.deadline)
        }

        func leave(_ turn: Turn) {
            let isCalling = turn.activeCall != nil
            state.withLock { $0.isStalled = $0.isStalled || isCalling }
        }

        func fail(_ error: DeviceError, where isInterrupted: (Wait) -> Bool) { state.withLock { $0.waits.values.filter(isInterrupted) }.forEach { $0.fail(error) } }

        func drain() async { _ = await state.withLock(\.tail)?.wait() }
    }

    // --- [TURNS]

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

        let connection: HIDConnection
        let target: Target
        let deadline: ContinuousClock.Instant
        let restoring: Bool
        private let log = Mutex(Log())

        fileprivate var writes: [Write] { log.withLock(\.writes) }
        fileprivate var activeCall: Task<Void, Never>? { log.withLock(\.activeCall) }

        fileprivate init(_ connection: HIDConnection, _ target: Target, until deadline: ContinuousClock.Instant, restoring: Bool) {
            (self.connection, self.target, self.deadline, self.restoring) = (connection, target, deadline, restoring)
        }

        func with<Value: Sendable>(on subject: Target? = nil, _ body: (inout State) throws(DeviceError) -> Value) throws(DeviceError) -> Value {
            try DeviceError.checkCancellation()
            try connection.confirm(restoring: restoring)
            try DeviceError.require(connection.watch.now() < deadline, .deadline)
            return try connection.state.withLock { state throws(DeviceError) in
                try DeviceError.require(state.accepts(subject ?? target), .staleTarget)
                return try body(&state)
            }
        }

        // --- [CALLS]

        private func call<Value: Sendable>(
            to subject: Target? = nil, admitting admit: @escaping @Sendable () throws(DeviceError) -> Void = {},
            _ body: @escaping @Sendable (Transport, @Sendable () throws(DeviceError) -> Duration) async throws(DeviceError) -> Value
        ) async throws(DeviceError) -> Value {
            log.withLock { $0.handoff = .pending }
            let transport = try with(on: subject) { state throws(DeviceError) in try DeviceError.require(state.transport, or: .closed) }
            let result = Deferred<Value, DeviceError>()
            let arrivals = connection.state.withLock { Array($0.capture.arrivals.values) }
            try await arrivals.async.forEach { arrival async throws(DeviceError) in
                try await connection.queue.bounded(arrival, for: subject ?? target, restoring: restoring, until: deadline)
            }
            log.withLock { log in
                log.activeCall = Task {
                    let outcome = await Result { () async throws(DeviceError) in
                        let value = try await body(transport) { () throws(DeviceError) in
                            try DeviceError.require(result.result == nil, .cancelled)
                            let isHeld = try self.with(on: subject) { !$0.capture.arrivals.isEmpty }
                            self.log.withLock { $0.handoff = isHeld ? .held : .pending }
                            try DeviceError.require(!isHeld, .busy)
                            try admit()
                            self.log.withLock { $0.handoff = .completed }
                            return self.connection.watch.now().duration(to: self.deadline)
                        }
                        try DeviceError.require(self.connection.watch.now() < self.deadline, .deadline)
                        return value
                    }
                    self.log.withLock { $0.activeCall = nil }
                    result.resolve(with: outcome)
                }
            }
            do throws(DeviceError) {
                return try await connection.queue.bounded(result, for: subject ?? target, restoring: restoring, until: deadline)
            } catch .busy where log.withLock({ $0.handoff == .held }) { return try await call(to: subject, admitting: admit, body) }
        }

        func report(_ type: HIDReportType, id: HIDReportID?) async throws(DeviceError) -> (report: HIDReport, reservation: Reservation?) {
            let (descriptor, registry) = (connection.descriptor, connection.watch.registry)
            try DeviceError.require(descriptor.wireLength(type, id: id) != nil, .unsupportedReport)
            let candidates = registry.state.withLock(\.replies)
            let bytes = try await call { transport, admit async throws(DeviceError) in try await transport.report(type, id, admit) }
            let report = try HIDReport(type: type, id: id, wireBytes: bytes)
            try descriptor.require(report)
            let reservation = registry.state.withLock { $0.settle(report, on: .control, from: Origin(connection, descriptor), among: candidates) }
            connection.revoke(connection.state.withLock { $0.session?.receive(report, at: $0.endpoint).expired } ?? [])
            return (report, reservation)
        }

        fileprivate func update(_ step: Update) async throws(DeviceError) -> Outcome {
            let refusal = connection.refusal(of: step)
            do throws(DeviceError) {
                return switch refusal {
                case let refusal?: .failed(refusal)
                case nil: try await call { transport, admit async throws(DeviceError) in try await transport.update(step, admit) }
                }
            } catch {
                try DeviceError.require(log.withLock { $0.handoff == .completed }, error)
                return .uncertain(error)
            }
        }

        // --- [EXCHANGES]

        func submit(
            _ request: HIDReport, to subject: Target? = nil, for purpose: Purpose = .query, expecting known: [Expectation]? = nil
        ) async throws(DeviceError) -> (submission: Submission, report: HIDReport?, event: Event?) {
            let (subject, descriptor, registry) = (subject ?? target, connection.descriptor, connection.watch.registry)
            let expected = try DeviceError.require(known == nil ? connection.state.withLock(\.session)?.replies(to: request, at: subject) : known, or: .unsupportedReport)
            let exchange = Exchange(target: subject, origin: Origin(connection, descriptor), deadline: deadline)
            let operation = restoring && purpose.operation == .edit ? .restore : purpose.operation
            try descriptor.require(request)
            try DeviceError.require(request.type != .input, .unsupportedReport)
            let admit: @Sendable () throws(DeviceError) -> Void = { [connection, restoring] () throws(DeviceError) in
                try registry.state.withLock { registry throws(DeviceError) in
                    try DeviceError.require(!registry.blocks(expected, from: exchange.origin), .ambiguousReply)
                    try connection.state.withLock { state throws(DeviceError) in
                        try state.session?.admit(request, for: purpose, to: subject, restoring: restoring)
                        registry.reserve(expected, for: exchange)
                    }
                }
            }
            let sent = await Result { () async throws(DeviceError) in
                try await call(to: subject, admitting: admit) { transport, admit async throws(DeviceError) in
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
            let isRefused = sent.failure?.isUnresolved == false
            registry.state.withLock { state in state.replies.removeAll { isRefused && $0.exchange.id == exchange.id } }
            let failure = sent.failure ?? answer?.failure
            try failure.map { DeviceError.transaction(write, cause: $0) }?.raise()
            return try (sent.get(), answer?.get().report, answer?.get().event)
        }

        private func answer(
            to exchange: Exchange, expecting expected: [Expectation], after sent: Result<Submission, DeviceError>
        ) async -> Result<(report: HIDReport, event: Event?), DeviceError>? {
            let awaitsInput = expected.contains { $0.isSample || $0.isRequired && $0.delay == nil }
            let input: Result<(report: HIDReport, event: Event?), DeviceError>? = switch (awaitsInput, sent) {
            case (false, _): nil
            case (true, .success):
                await Result { () async throws(DeviceError) in try await connection.queue.bounded(exchange.answer, for: exchange.target, restoring: restoring, until: deadline) }
            case (true, .failure): exchange.answer.result ?? .failure(.unanswered)
            }
            return switch (sent, input, expected.compactMap(\.delay).first) {
            case (.success(let submission), nil, let delay?), (.success(let submission), .success?, let delay?):
                await Result { () async throws(DeviceError) in try await control(submission.report, after: delay, for: exchange) }
            default: input
            }
        }

        private func control(_ request: HIDReport, after delay: Duration, for exchange: Exchange) async throws(DeviceError) -> (report: HIDReport, event: Event?) {
            let wake = min(deadline, connection.watch.now().advanced(by: delay))
            try await connection.queue.bounded(Deferred<Void, DeviceError>(), for: target, restoring: restoring, until: wake, expiring: .success(()))
            let (report, reservation) = try await self.report(.feature, id: request.id)
            let expectation = try DeviceError.require(reservation?.exchange.id == exchange.id ? reservation?.expectation : nil, or: .unexpectedReply(report))
            return (try expectation.outcome(report).get(), nil)
        }

        func query(_ request: HIDReport) async throws(DeviceError) -> HIDReport { try DeviceError.require(try await submit(request).report, or: .unanswered) }

        fileprivate func replies(to request: HIDReport, isExplicit: Bool) async throws(DeviceError) -> [Expectation] {
            let session = connection.state.withLock(\.session)
            try await session?.authorize(request, isExplicit: isExplicit, on: self)
            return try session?.replies(to: request, at: target) ?? Expectation.unknown
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection {
    func turn<Value: Sendable>(
        to target: Target, until deadline: ContinuousClock.Instant, restoring: Bool = false, _ body: @Sendable (Turn) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        let (turn, left) = (Turn(self, target, until: deadline, restoring: restoring), Deferred<Void, Never>())
        defer {
            queue.leave(turn)
            left.resolve()
        }
        try await queue.enter(turn, leaving: left)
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

    public func exchange(
        _ report: HIDReport, to target: Target? = nil, matching replies: [HIDReport.Reply], until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> Event {
        try await turn(to: target ?? self.target, until: deadline) { turn async throws(DeviceError) in
            let (refusals, answers) = (replies.filter(\.isRefusal), replies.filter { !$0.isRefusal })
            try DeviceError.require(replies.allSatisfy(\.isFramed), .unsupportedReport)
            try DeviceError.require(!answers.isEmpty && !refusals.contains { answers.contains(where: $0.intersects) }, .ambiguousReply)
            let known = try await turn.replies(to: report, isExplicit: target != nil).filter { reply in reply.path == .interrupt }
            let expected = try known.map { reply throws(DeviceError) in try reply.selecting(replies) }
            return try DeviceError.require(try await turn.submit(report, for: Purpose(operation: .exchange), expecting: expected).event, or: .unanswered)
        }
    }

    public func update(_ steps: [Update], until deadline: ContinuousClock.Instant) async -> [Outcome] {
        do throws(DeviceError) {
            return try await turn(to: target, until: deadline) { turn async throws(DeviceError) in
                var results: [Outcome] = []
                do throws(DeviceError) {
                    for step in steps {
                        try await results.append(turn.update(step))
                        try results.last?.interruption?.raise()
                    }
                } catch { results += repeatElement(.skipped(error), count: steps.count - results.count) }
                return results
            }
        } catch { return steps.map { _ in .skipped(error) } }
    }

    fileprivate func refusal(of step: Update) -> DeviceError? {
        let index = Dictionary(uniqueKeysWithValues: elements.map { ($0.id, $0) })
        let (ids, bytes): ([Element.ID], [Element.ID: Data]) = switch step {
        case .read(let ids, _): (ids, [:])
        case .write(let bytes): (Array(bytes.keys), bytes)
        }
        let written = bytes.keys.compactMap { index[$0] }
        let (type, reportID) = (written.first?.type, written.first?.reportID)
        let isGrouped = type != .input && written.allSatisfy { $0.type == type && $0.reportID == reportID }
        let isValid = isGrouped && written.allSatisfy { bytes[$0.id]?.count == (Int($0.reportSize) + 7) / 8 }
        return attachment.key.isCollection ? .unsupportedRoute : !ids.allSatisfy { index[$0] != nil } ? .staleTarget : ids.isEmpty || !isValid ? .unsupportedReport : nil
    }

    // --- [EDITS]

    func edit<Value: Observation, Request: Sendable>(
        _ request: Request, of target: Target, expecting prior: Value, until deadline: ContinuousClock.Instant,
        planning plan: @Sendable (Value, Turn) async throws(DeviceError) -> [Step]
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
            var stopped: DeviceError?
            do throws(DeviceError) {
                let steps = try await plan(prior, turn)
                let confirmation = steps.prefix(1).map { _ in Step { turn async throws(DeviceError) in try await turn.verifyOccupant(target) } }
                for step in confirmation + steps { try await step.perform(turn) }
            } catch { stopped = error.stage }
            let writes = turn.writes
            return switch (writes.first, stopped) {
            case (nil, let failure?): throw failure
            case (nil, nil): .unchanged(prior)
            case (.some, _): .attempted(prior: prior, requested: request, writes: writes, stopped: stopped, readback: await Result { () async throws(DeviceError) in try await read(turn) })
            }
        }
    }
}

extension HIDConnection.Outcome {
    fileprivate var interruption: DeviceError? { if case .uncertain(let cause) = self { cause } else { nil } }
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
