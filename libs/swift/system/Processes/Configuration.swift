internal import AsyncAlgorithms
public import Concurrency
internal import Encoding
internal import Files
public import Foundation
public import Subprocess
internal import Synchronization
public import System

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
        return try await run(input: .none, output: .sequence, error: .string(limit: max(0, errorLimit)), accepting: accepts, end: end) { execution async throws(ProcessError) in
            let lines = execution.standardOutput.strings(separatedBy: separator, bufferingPolicy: .maxLineLength(max(0, maxLineBytes)))
            return try await body(
                chain(
                    lines,
                    AsyncThrowingStream {
                        end.resolve()
                        return nil
                    }
                ).mapError(ProcessError.init(classifying:)))
        }.closureResult
    }

    public func withOutputPipes<Input: InputProtocol, Value: Sendable>(
        input: Input, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        _ body: (Execution<Input, FileDescriptorOutput, FileDescriptorOutput>, (standardOutput: ThrowingStream<Data, Errno>, standardError: ThrowingStream<Data, Errno>)) async throws(ProcessError) ->
            Value
    ) async throws(ProcessError) -> ExecutionResult<Value, FileDescriptorOutput, FileDescriptorOutput> {
        let (output, error) = try ProcessError.catching { try (OutputPipe(), OutputPipe()) }
        return try await run(input: input, output: output.destination, error: error.destination, accepting: accepts) { execution async throws(ProcessError) in
            defer {
                await output.close()
                await error.close()
            }
            try ProcessError.catching { try [output, error].forEach { pipe in try pipe.finishSpawning() } }
            async let _ = Self.finishPipes([output, error], when: execution.processIdentifier)
            return try await body(execution, (output.chunks, error.chunks))
        }
    }

    private static func finishPipes(_ pipes: [OutputPipe], when child: ProcessIdentifier) async {
        switch try? await TerminationStatus.pending(for: child, waiting: true) {
        case .some: pipes.forEach { pipe in pipe.finishWhenEmpty() }
        case nil: ()
        }
    }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> ExecutionResult<Value, Output, ErrorOutput> { try await run(input: input, output: output, error: error, accepting: accepts, end: nil, body: body) }

    private func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool, end: Deferred<Void, Never>?,
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> ExecutionResult<Value, Output, ErrorOutput> {
        try ProcessError.checkCancellation()
        var accepted: Bool?
        let outcome = await Result { () async throws(ProcessError) in
            try await ProcessError.catching {
                try await Subprocess.run(self, input: input, output: output, error: error) { execution in
                    let result = await Result { () async throws(ProcessError) in try await body(execution) }
                    let stopping: Execution<Input, Output, ErrorOutput>? =
                        switch result {
                        case _ where Task.isCancelled, .success where end?.isResolved != false: nil
                        case .success, .failure: execution
                        }
                    let (group, child): (Execution<Input, Output, ErrorOutput>?, Execution<Input, Output, ErrorOutput>?) =
                        switch (platformOptions.createSession, platformOptions.processGroupID) {
                        case (true, _), (_, 0?): (execution, nil)
                        case (false, _): (nil, stopping)
                        }
                    await child?.teardown(using: platformOptions.teardownSequence)
                    accepted = try await group?.finish(stopped: stopping != nil, drained: end?.isResolved == true, using: platformOptions.teardownSequence, accepting: accepts)
                    return try result.get()
                }
            }
        }
        try ProcessError.checkCancellation()
        let result = try outcome.get()
        switch result.terminationStatus {
        case let status where end?.isResolved == false || (accepted ?? accepts(status)): return result
        case let status:
            let diagnostics = result.standardError as? String ?? (result.standardError as? any Sequence<UInt8>).map { bytes in String(decoding: Array(bytes), as: UTF8.self) }
            throw .exit(executable, status, standardError: diagnostics ?? "")
        }
    }
}

extension Execution {
    fileprivate func finish(stopped: Bool, drained: Bool, using teardown: [TeardownStep], accepting accepts: (TerminationStatus) -> Bool) async throws(ProcessError) -> Bool? {
        let streaming = Output.self == SequenceOutput.self || Error.self == SequenceOutput.self
        let interrupted = stopped || Task.isCancelled
        let stopping: Self? = switch stopped {
        case true:
            switch try await ProcessError.catching({ try await TerminationStatus.pending(for: processIdentifier, waiting: false) }) {
            case nil: self
            case .some: nil
            }
        case false: nil
        }
        await stopping?.teardown(using: teardown)
        let status = await Result { () async throws(ProcessError) in
            try await ProcessError.catching {
                try await (self as? Execution<CustomWriteInput, Output, Error>)?.standardInputWriter.finish()
                return try await withTaskCancellationShield { try await TerminationStatus.pending(for: processIdentifier, waiting: !streaming || drained || interrupted) }
            }
        }
        switch status {
        case .success(let status?) where !interrupted && !Task.isCancelled && accepts(status): return true
        case .success(.some):
            _ = try? send(signal: .kill, toProcessGroup: true)
            return interrupted
        case .failure(.system(.noChildProcess)): throw .system(.noChildProcess)
        case .failure(.system(.noSuchProcess)): throw .system(.noSuchProcess)
        case .success(nil):
            await self.teardown(using: teardown)
            _ = try? send(signal: .kill, toProcessGroup: true)
            return nil
        case .failure(let error):
            await self.teardown(using: teardown)
            _ = try? send(signal: .kill, toProcessGroup: true)
            throw error
        }
    }
}

private final class OutputPipe: Sendable {
    let chunks: ThrowingStream<Data, Errno>
    let finishWhenEmpty: @Sendable () -> Void
    let close: @Sendable () async -> Void
    let destination: FileDescriptorOutput
    private let writer: Mutex<OwnedFileDescriptor?>

    init() throws(Errno) {
        let ends = try FileDescriptor.pipe(options: .closeOnExec)
        writer = Mutex(OwnedFileDescriptor(ends.writeEnd))
        destination = .fileDescriptor(ends.writeEnd, closeAfterSpawningProcess: false)
        (chunks, finishWhenEmpty, close) = try OwnedFileDescriptor(ends.readEnd).readPipe()
    }

    func finishSpawning() throws(Errno) { try writer.withLock { owner throws(Errno) in try owner.take()?.close() } }
}
