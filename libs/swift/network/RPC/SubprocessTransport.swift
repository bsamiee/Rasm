package import Encoding
import Foundation
package import Subprocess

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RPCConnection {
    package static func runProcess<Value: Sendable>(
        _ configuration: Subprocess.Configuration,
        timeout: Duration,
        maxLineBytes: Int = defaultMaxJSONLineBytes,
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(RPCError) -> JSONValue,
        failure: @escaping @Sendable (RPCFailure) -> Failure,
        _ body: @escaping @Sendable (RPCConnection) async -> Value,
    ) async throws(Failure) -> (status: TerminationStatus, value: Value) {
        let result: ExecutionResult<Value, SequenceOutput, DiscardedOutput>
        do {
            result = try await Subprocess.run(configuration, input: .inputWriter, output: .sequence, error: .discarded) { execution in
                let input = execution.standardInputWriter
                let lines = execution.standardOutput.map { buffer in unsafe buffer.withUnsafeBytes { bytes in unsafe Data(bytes) } }.jsonLines(maxBytes: maxLineBytes)
                let value = await run(
                    reading: lines,
                    writing: { line in _ = try await input.write(line) },
                    timeout: timeout,
                    handler: handler,
                    failure: failure,
                    body,
                )
                try await input.finish()
                return value
            }
        } catch {
            throw failure(RPCFailure(subject: "\(configuration.executable)", cause: error))
        }
        return (result.terminationStatus, result.closureResult)
    }
}
