import Concurrency
package import Subprocess

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Configuration {
    @discardableResult
    package func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input,
        output: Output,
        error: ErrorOutput,
        within timeout: Duration? = nil,
        body: @escaping @Sendable (Execution<Input, Output, ErrorOutput>) async throws -> Value,
    ) async throws(ProcessFailure) -> ExecutionResult<Value, Output, ErrorOutput> where ErrorOutput.OutputType == String {
        let subject = "\(executable) \(arguments)"
        let execute: @Sendable () async throws(ProcessFailure) -> ExecutionResult<Value, Output, ErrorOutput> = { () async throws(ProcessFailure) in
            let result: ExecutionResult<Value, Output, ErrorOutput>
            do {
                result = try await Subprocess.run(self, input: input, output: output, error: error, body: body)
                try Task.checkCancellation()
            } catch {
                throw ProcessFailure(subject: subject, error)
            }
            guard result.terminationStatus.isSuccess else { throw ProcessFailure(subject: subject, reason: .exit(result.terminationStatus, standardError: result.standardError)) }
            return result
        }
        guard let timeout else { return try await execute() }
        return try await Task.withTimeout(timeout, expired: ProcessFailure(subject: subject, reason: .timedOut(timeout)), execute)
    }
}
