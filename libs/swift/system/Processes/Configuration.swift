internal import AsyncAlgorithms
public import Concurrency
internal import Encoding
internal import Files
public import Foundation
public import Subprocess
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
        try ProcessError.checkCancellation()
        let end = Deferred<Void, Never>()
        return try await execute(input: .none, output: .sequence, error: .string(limit: max(0, errorLimit)), accepting: accepts, end: end) { execution async throws(ProcessError) in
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

    @discardableResult public func run<Input: InputProtocol, Value: Sendable>(
        input: Input = .none, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        _ body: (Execution<Input, FileDescriptorOutput, FileDescriptorOutput>, (standardOutput: ThrowingStream<Data, Errno>, standardError: ThrowingStream<Data, Errno>)) async throws(ProcessError) ->
            Value
    ) async throws(ProcessError) -> ExecutionResult<Value, FileDescriptorOutput, FileDescriptorOutput> {
        try ProcessError.checkCancellation()
        let output = try OutputPipe()
        let error = try OutputPipe()
        let (stdout, stderr) = (output.reader, error.reader)
        return try await execute(input: input, output: output.destination(), error: error.destination(), accepting: accepts, end: nil) { execution async throws(ProcessError) in
            defer {
                await stdout.close()
                await stderr.close()
            }
            async let _ = Self.finishPipes([stdout, stderr], when: execution.processIdentifier)
            return try await body(execution, (stdout.chunks, stderr.chunks))
        }
    }

    private static func finishPipes(_ pipes: [ChunkReader], when child: ProcessIdentifier) async {
        do throws(Errno) {
            _ = try await TerminationStatus.pending(for: child)
            pipes.forEach { pipe in pipe.finish() }
        } catch .canceled {} catch { pipes.forEach { pipe in pipe.finish(throwing: error) } }
    }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> ExecutionResult<Value, Output, ErrorOutput> {
        try ProcessError.checkCancellation()
        return try await execute(input: input, output: output, error: error, accepting: accepts, end: nil, body: body)
    }

    private func execute<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool, end: Deferred<Void, Never>?,
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> ExecutionResult<Value, Output, ErrorOutput> {
        var accepted: Bool?
        let outcome = await Result { () async throws(ProcessError) in
            try await ProcessError.catching {
                try await Subprocess.run(self, input: input, output: output, error: error) { execution in
                    let result = await Result { () async throws(ProcessError) in try await body(execution) }
                    let stopped = switch result {
                    case .success: end?.isResolved == false
                    case .failure: true
                    }
                    accepted = try await execution.finish(using: platformOptions, stopped: stopped, drained: end?.isResolved == true, accepting: accepts)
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
    fileprivate func finish(using options: PlatformOptions, stopped: Bool, drained: Bool, accepting accepts: (TerminationStatus) -> Bool) async throws(ProcessError) -> Bool? {
        let ownsGroup = options.processGroupID.map { $0 == 0 } ?? options.createSession
        let openStream = !drained && (Output.self == SequenceOutput.self || Error.self == SequenceOutput.self)
        let shouldStop = !Task.isCancelled && (stopped || (ownsGroup && openStream))
        return try await ProcessError.catching {
            let running = try shouldStop && TerminationStatus.pendingNow(for: processIdentifier) == nil
            switch (ownsGroup, running) {
            case (false, false): return nil
            case (false, true):
                await teardown(using: options.teardownSequence)
                return nil
            case (true, true): await teardown(using: options.teardownSequence)
            case (true, false): try await (self as? Execution<CustomWriteInput, Output, Error>)?.standardInputWriter.finish()
            }
            let status = try await withTaskCancellationShield { try await TerminationStatus.pending(for: processIdentifier) }
            let accepted = !stopped && !Task.isCancelled && accepts(status)
            switch accepted && !running {
            case true: return true
            case false:
                do throws(SubprocessError) { try send(signal: .kill, toProcessGroup: true) } catch where error.underlyingError == .noSuchProcess {}
                return accepted
            }
        }
    }
}

private struct OutputPipe: ~Copyable {
    let reader: ChunkReader
    private let writer: OwnedFileDescriptor

    init() throws(ProcessError) {
        let ends = try ProcessError.catching { try FileDescriptor.pipe(options: .closeOnExec) }
        writer = OwnedFileDescriptor(ends.writeEnd)
        reader = try ProcessError.catching { try ChunkReader(pipe: OwnedFileDescriptor(ends.readEnd)) }
    }

    consuming func destination() -> FileDescriptorOutput { .fileDescriptor(writer.relinquish(), closeAfterSpawningProcess: true) }
}
