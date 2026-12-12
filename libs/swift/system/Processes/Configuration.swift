internal import Concurrency
package import Errors
package import Subprocess

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Configuration {
    package static let outputByteLimit = 1 << 20

    private var subject: String { "\(executable) \(arguments)" }

    @discardableResult package func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, subject: String? = nil, accepting accepts: ((TerminationStatus) -> Bool)? = nil,
        body: (Execution<Input, Output, ErrorOutput>) async throws -> Value
    ) async throws(DomainError<ProcessReason>) -> ExecutionResult<Value, Output, ErrorOutput> {
        try await Self.execute(subject: subject ?? self.subject, accepting: accepts) { try await Subprocess.run(self, input: input, output: output, error: error, body: body).outcome }
    }

    @discardableResult package func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, within timeout: Duration?, subject: String? = nil, clock: some Clock<Duration> & Sendable = ContinuousClock(),
        accepting accepts: (@Sendable (TerminationStatus) -> Bool)? = nil, body: @escaping @Sendable (Execution<Input, Output, ErrorOutput>) async throws -> Value
    ) async throws(DomainError<ProcessReason>) -> ExecutionResult<Value, Output, ErrorOutput> {
        try await Self.execute(subject: subject ?? self.subject, within: timeout, clock: clock, accepting: accepts) {
            try await Subprocess.run(self, input: input, output: output, error: error, body: body).outcome
        }
    }

    package static func execute<Value>(
        subject: String, accepting accepts: ((TerminationStatus) -> Bool)? = nil, _ spawn: () async throws -> (status: TerminationStatus, standardError: String, value: Value)
    ) async throws(DomainError<ProcessReason>) -> Value {
        try await DomainError<ProcessReason>.catching(subject: subject) {
            let outcome = try await spawn()
            if accepts == nil { try Task.checkCancellation() }
            guard accepts?(outcome.status) ?? outcome.status.isSuccess else { throw DomainError<ProcessReason>(subject: subject, reason: .exit(outcome.status, standardError: outcome.standardError)) }
            return outcome.value
        }
    }

    package static func execute<Value: Sendable>(
        subject: String, within timeout: Duration?, clock: some Clock<Duration> & Sendable = ContinuousClock(), accepting accepts: (@Sendable (TerminationStatus) -> Bool)? = nil,
        _ spawn: @escaping @Sendable () async throws -> (status: TerminationStatus, standardError: String, value: Value)
    ) async throws(DomainError<ProcessReason>) -> Value {
        guard let timeout else { return try await execute(subject: subject, accepting: accepts, spawn) }
        return try await Task.withTimeout(timeout, expired: DomainError<ProcessReason>(subject: subject, reason: .timedOut(timeout)), clock: clock) { () async throws(DomainError<ProcessReason>) in
            try await execute(subject: subject, accepting: accepts, spawn)
        }
    }
}

extension ExecutionResult { fileprivate var outcome: (status: TerminationStatus, standardError: String, value: Self) { (terminationStatus, standardError as? String ?? "", self) } }
