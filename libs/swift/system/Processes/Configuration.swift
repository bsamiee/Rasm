internal import Concurrency
package import Errors
package import Subprocess

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Configuration {
    @discardableResult
    package func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input,
        output: Output,
        error: ErrorOutput,
        within timeout: Duration? = nil,
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
        body: @escaping @Sendable (Execution<Input, Output, ErrorOutput>) async throws -> Value,
    ) async throws(DomainError<ProcessReason>) -> ExecutionResult<Value, Output, ErrorOutput> where ErrorOutput.OutputType == String {
        let subject = "\(executable) \(arguments)"
        return try await Self.execute(subject: subject, within: timeout, clock: clock) {
            let result = try await Subprocess.run(self, input: input, output: output, error: error, body: body)
            return (status: result.terminationStatus, standardError: result.standardError, value: result)
        }
    }

    package static func execute<Value: Sendable>(
        subject: String,
        within timeout: Duration? = nil,
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
        _ spawn: @escaping @Sendable () async throws -> (status: TerminationStatus, standardError: String, value: Value),
    ) async throws(DomainError<ProcessReason>) -> Value {
        let run: @Sendable () async throws(DomainError<ProcessReason>) -> Value = { () async throws(DomainError<ProcessReason>) in
            do {
                let outcome = try await spawn()
                try Task.checkCancellation()
                guard outcome.status.isSuccess else {
                    throw DomainError<ProcessReason>(subject: subject, reason: .exit(outcome.status, standardError: outcome.standardError))
                }
                return outcome.value
            } catch {
                throw DomainError<ProcessReason>(subject: subject, error)
            }
        }
        guard let timeout else { return try await run() }
        return try await Task.withTimeout(timeout, expired: DomainError<ProcessReason>(subject: subject, reason: .timedOut(timeout)), clock: clock, run)
    }
}
