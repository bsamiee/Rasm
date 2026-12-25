internal import AsyncAlgorithms
internal import Concurrency
internal import Darwin
internal import Encoding
public import Subprocess

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Configuration {
    public static let outputByteLimit = 1 << 20

    @discardableResult public func output<Output: OutputProtocol>(
        _ output: Output = StringOutput<UTF8>.string(limit: Configuration.outputByteLimit), input: some InputProtocol = .none, errorLimit: Int = Configuration.outputByteLimit,
        within timeout: Duration? = nil, clock: some Clock<Duration> = SuspendingClock(), accepting accepts: @escaping @Sendable (TerminationStatus) -> Bool = { status in status.isSuccess }
    ) async throws(ProcessError) -> Output.OutputType {
        let capture = { @Sendable () async throws(ProcessError) in try await run(input: input, output: output, error: .string(limit: max(0, errorLimit)), accepting: accepts) { _ in }.standardOutput }
        return switch timeout {
        case nil: try await capture()
        case let timeout?:
            switch try await Task.withDeadline(in: timeout, clock: clock, capture) {
            case let captured?: captured
            case nil: throw ProcessError.timedOut(timeout)
            }
        }
    }

    public func lines<Value: Sendable>(
        separatedBy separator: SubprocessOutputSequence.StringSequence<UTF8>.Separator = .unicodeScalarSequence(["\n"]), maxLineBytes: Int = Configuration.outputByteLimit,
        errorLimit: Int = Configuration.outputByteLimit, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        _ body: (any AsyncSequence<String, ProcessError> & Sendable) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> Value {
        let end = Deferred<Void, Never>()
        let acceptsEnding = { (status: TerminationStatus) in !end.isResolved || accepts(status) }
        return try await run(input: .none, output: .sequence, error: .string(limit: max(0, errorLimit)), accepting: acceptsEnding) { execution async throws(ProcessError) in
            let lines = execution.standardOutput.strings(separatedBy: separator, bufferingPolicy: .maxLineLength(max(0, maxLineBytes)))
            let value = try await body(
                chain(
                    lines,
                    AsyncThrowingStream {
                        end.resolve()
                        return nil
                    }
                ).mapError(ProcessError.init(classifying:)))
            switch end.isResolved || Task.isCancelled {
            case true: ()
            case false:
                await execution.teardown(using: platformOptions.teardownSequence)
                killpg(execution.processIdentifier.value, SIGKILL)
            }
            return value
        }.closureResult
    }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> ExecutionResult<Value, Output, ErrorOutput> {
        try ProcessError.checkCancellation()
        var leader: ProcessIdentifier?
        do throws(ProcessError) {
            let outcome = await Result { () async throws(ProcessError) in
                try await ProcessError.catching {
                    try await Subprocess.run(self, input: input, output: output, error: error) { execution in
                        leader = execution.processIdentifier
                        return try await body(execution)
                    }
                }
            }
            try ProcessError.checkCancellation()
            let result = try outcome.get()
            switch result.terminationStatus {
            case let status where accepts(status): return result
            case let status:
                let diagnostics = result.standardError as? String ?? (result.standardError as? any Sequence<UInt8>).map { bytes in String(decoding: Array(bytes), as: UTF8.self) }
                throw .exit(executable, status, standardError: diagnostics ?? "")
            }
        } catch {
            _ = leader.map { leader in killpg(leader.value, SIGKILL) }
            throw error
        }
    }
}
