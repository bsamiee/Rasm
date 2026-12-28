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
            let exhausted = AsyncThrowingStream<String, any Error> {
                end.resolve()
                return nil
            }
            return try await body(chain(lines, exhausted).mapError(ProcessError.init(classifying:)))
        }.closureResult
    }

    @discardableResult public func run<Input: InputProtocol, Value: Sendable>(
        input: Input, output _: SequenceOutput = .sequence, error _: SequenceOutput = .sequence, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        body: ((execution: Execution<Input, FileDescriptorOutput, FileDescriptorOutput>, standardOutput: ThrowingStream<Data, Errno>, standardError: ThrowingStream<Data, Errno>))
            async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> (processIdentifier: ProcessIdentifier, terminationStatus: TerminationStatus, standardOutput: Void, standardError: Void, closureResult: Value) {
        try ProcessError.checkCancellation()
        let output = try OutputPipe()
        let error = try OutputPipe()
        let (stdout, stderr) = (output.reader, error.reader)
        return try await execute(input: input, output: output.destination(), error: error.destination(), accepting: accepts, pipes: [stdout, stderr]) { execution async throws(ProcessError) in
            try await body((execution, stdout.chunks, stderr.chunks))
        }
    }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> (
        processIdentifier: ProcessIdentifier, terminationStatus: TerminationStatus, standardOutput: Output.OutputType, standardError: ErrorOutput.OutputType, closureResult: Value
    ) {
        try ProcessError.checkCancellation()
        return try await execute(input: input, output: output, error: error, accepting: accepts, body: body)
    }

    private func execute<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool, end: Deferred<Void, Never>? = nil, pipes: [ChunkReader] = [],
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> (
        processIdentifier: ProcessIdentifier, terminationStatus: TerminationStatus, standardOutput: Output.OutputType, standardError: ErrorOutput.OutputType, closureResult: Value
    ) {
        let outcome = await Result { () async throws(ProcessError) in
            try await ProcessError.catching {
                try await Subprocess.run(self, input: input, output: output, error: error) { execution in
                    let group = platformOptions.processGroupID.map { $0 == 0 } ?? platformOptions.createSession
                    let watch = TerminationStatus.observe(execution.processIdentifier, group: group, finishing: pipes)
                    defer { await watch?.end() }
                    let result = await Result { () async throws(ProcessError) in try await body(execution) }
                    await withTaskCancellationShield { await pipes.async.forEach { pipe in await pipe.close() } }
                    let interrupted =
                        switch result {
                        case .success: end?.isResolved == false
                        case .failure: true
                        }
                    let finished = await Result {
                        try await execution.finish(using: platformOptions.teardownSequence, stopped: interrupted, streaming: end == nil, group: watch?.group, accepting: accepts)
                    }
                    return (result, finished)
                }
            }
        }
        try ProcessError.checkCancellation()
        let result = try outcome.get()
        let (read, finished) = result.closureResult
        let value = try read.get()
        let accepted = try ProcessError.catching { try finished.get() }
        switch result.terminationStatus {
        case let status where end?.isResolved == false || (accepted ?? accepts(status)): return (result.processIdentifier, status, result.standardOutput, result.standardError, value)
        case let status:
            let diagnostics = result.standardError as? String ?? (result.standardError as? any Sequence<UInt8>).map { bytes in String(decoding: Array(bytes), as: UTF8.self) }
            throw .exit(executable, status, standardError: diagnostics ?? "")
        }
    }
}

extension Execution {
    package func killRemainingProcessGroup() throws(SubprocessError) {
        do throws(SubprocessError) { try send(signal: .kill, toProcessGroup: true) } catch {
            switch error.underlyingError {
            case .noSuchProcess: ()
            case .notPermitted where ProcessInstance.groupHasExited(processIdentifier.value): ()
            default: throw error
            }
        }
    }

    fileprivate func finish(
        using teardown: [TeardownStep], stopped: Bool, streaming: Bool, group: Deferred<TerminationStatus, Errno>?, accepting accepts: (TerminationStatus) -> Bool
    ) async throws(any Swift::Error) -> Bool? {
        let openStream = group != nil && streaming && (Output.self == SequenceOutput.self || Error.self == SequenceOutput.self)
        let stopping = try !Task.isCancelled && (stopped || openStream) && TerminationStatus.pending(for: processIdentifier) == nil
        let (ending, writing): (Self?, Execution<CustomWriteInput, Output, Error>?) = stopping ? (self, nil) : (nil, self as? Execution<CustomWriteInput, Output, Error>)
        await ending?.teardown(using: teardown)
        try await writing?.standardInputWriter.finish()
        switch group {
        case nil: return nil
        case let exit?:
            let status = try await withTaskCancellationShield { try await (exit.outcome() ?? .failure(.canceled)).get() }
            let accepted = !stopped && !Task.isCancelled && accepts(status)
            try (accepted ? ending : self)?.killRemainingProcessGroup()
            return accepted
        }
    }
}

private struct OutputPipe: ~Copyable {
    let reader: ChunkReader
    private let writer: OwnedFileDescriptor

    init() throws(ProcessError) {
        let ends = try ProcessError.catching { try FileDescriptor.pipe(options: .closeOnExec) }
        let writer = OwnedFileDescriptor(ends.writeEnd)
        reader = try ProcessError.catching { try ChunkReader(pipe: OwnedFileDescriptor(ends.readEnd)) }
        self.writer = writer
    }

    consuming func destination() -> FileDescriptorOutput { .fileDescriptor(writer.relinquish(), closeAfterSpawningProcess: true) }
}
