internal import AsyncAlgorithms
internal import CasePathsCore
public import Concurrency
internal import Encoding
package import Files
public import Foundation
public import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Configuration {
    fileprivate enum Completion {
        case drained
        case prefix
        case answer
    }

    public static let outputByteLimit = 1 << 20

    // --- [INVOCATION]

    @discardableResult public func output<Output: OutputProtocol>(
        _ output: Output = StringOutput<UTF8>.string(limit: Configuration.outputByteLimit), input: some InputProtocol = .none, errorLimit: Int = Configuration.outputByteLimit,
        within timeout: Duration? = nil, clock: some Clock<Duration> = SuspendingClock(), accepting accepts: @escaping @Sendable (TerminationStatus) -> Bool = { status in status.isSuccess }
    ) async throws(ProcessError) -> Output.OutputType {
        try ProcessError.checkCancellation()
        return switch timeout {
        case nil: try await capture(output, input: input, errorLimit: errorLimit, accepting: accepts)
        case let timeout?:
            switch try await Task.withDeadline(in: timeout, clock: clock, { () async throws(ProcessError) in try await capture(output, input: input, errorLimit: errorLimit, accepting: accepts) }) {
            case let captured?: captured
            case nil: throw .timedOut(timeout)
            }
        }
    }

    public func lines<Value: Sendable>(
        separatedBy separator: SubprocessOutputSequence.StringSequence<UTF8>.Separator = .unicodeScalarSequence(["\n"]), maxLineBytes: Int = Configuration.outputByteLimit,
        errorLimit: Int = Configuration.outputByteLimit, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        _ body: (any AsyncSequence<String, ProcessError> & Sendable) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> Value {
        try admit()
        return try await execute(input: .none, output: .sequence, error: .string(limit: max(0, errorLimit)), accepting: accepts) { execution async throws(ProcessError) in
            let end = Deferred<Void, Never>()
            let lines = execution.standardOutput.strings(separatedBy: separator, bufferingPolicy: .maxLineLength(max(0, maxLineBytes)))
            let exhausted = AsyncThrowingStream<String, any Error> {
                (Task.isCancelled ? nil : end)?.resolve()
                return nil
            }
            let value = try await body(chain(lines, exhausted).mapError(ProcessError.init(_:)))
            return (value, end.isResolved ? .drained : .answer)
        }.closureResult
    }

    @discardableResult public func run<Input: InputProtocol, Value: Sendable>(
        input: Input, output _: SequenceOutput = .sequence, error _: SequenceOutput = .sequence, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        body: ((execution: Execution<Input, FileDescriptorOutput, FileDescriptorOutput>, standardOutput: ThrowingStream<Data, Errno>, standardError: ThrowingStream<Data, Errno>))
            async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> (processIdentifier: ProcessIdentifier, terminationStatus: TerminationStatus, standardOutput: Void, standardError: Void, closureResult: Value) {
        try admit()
        var output = try ProcessError.catching { try OutputPipe() }
        let stdout = output.reader
        defer { await stdout.close() }
        var error = try ProcessError.catching { try OutputPipe() }
        let stderr = error.reader
        defer { await stderr.close() }
        return try await execute(input: input, output: output.destination, error: error.destination, accepting: accepts, pipes: [stdout, stderr]) { execution async throws(ProcessError) in
            try [output.closeWriter(), error.closeWriter()].compactMap(\.self).first?.raise()
            try ProcessError.checkCancellation()
            let value = try await body((execution, stdout.chunks, stderr.chunks))
            return (value, stdout.exhausted && stderr.exhausted ? .drained : .prefix)
        }
    }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> (
        processIdentifier: ProcessIdentifier, terminationStatus: TerminationStatus, standardOutput: Output.OutputType, standardError: ErrorOutput.OutputType, closureResult: Value
    ) { try await run(input: input, output: output, error: error, accepting: accepts, streamsExhausted: { _ in false }, body: body) }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess }, streamsExhausted: (Value) -> Bool,
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> (
        processIdentifier: ProcessIdentifier, terminationStatus: TerminationStatus, standardOutput: Output.OutputType, standardError: ErrorOutput.OutputType, closureResult: Value
    ) {
        try admit()
        return try await execute(input: input, output: output, error: error, accepting: accepts) { execution async throws(ProcessError) in
            let value = try await body(execution)
            let isStreaming = Output.self == SequenceOutput.self || ErrorOutput.self == SequenceOutput.self
            return (value, isStreaming && !streamsExhausted(value) ? .prefix : .drained)
        }
    }

    package func session<Value: Sendable, Diagnostics: Sendable>(
        input: consuming OwnedFileDescriptor, closingInput: @escaping @Sendable () async -> Void = {}, exitGrace: Duration,
        diagnostics: @escaping @Sendable (ThrowingStream<Data, Errno>) async -> Diagnostics, _ body: @escaping @Sendable (ProcessIdentifier, ThrowingStream<Data, Errno>) async -> Value
    ) async throws(ProcessError) -> (value: Value?, diagnostics: Diagnostics, status: TerminationStatus, failures: [ProcessError]) {
        var unclaimed: (@Sendable () async -> Void)? = closingInput
        defer { await withTaskCancellationShield { await unclaimed?() } }
        try admit()
        let reading = FileDescriptorInput.fileDescriptor(input.descriptor, closeAfterSpawningProcess: false)
        var input: OwnedFileDescriptor? = consume input
        var output = try ProcessError.catching { try OutputPipe() }
        let stdout = output.reader
        defer { await stdout.close() }
        var error = try ProcessError.catching { try OutputPipe() }
        let stderr = error.reader
        defer { await stderr.close() }
        var patient = self
        patient.platformOptions.teardownSequence.insert(.send(signal: Signal(rawValue: 0), allowedDurationToNextStep: exitGrace), at: 0)
        let (outcome, run) = await patient.supervise(
            input: reading, output: output.destination, error: error.destination, pipes: [stdout, stderr],
            beforeShutdown: {
                await closingInput()
                await stdout.close()
            },
            { execution, exit, stop in
                unclaimed = nil
                _ = input.take()
                let failures = [output.closeWriter(), error.closeWriter(), Task.isCancelled ? .cancelled : nil].compactMap(\.self)
                async let read = withTaskCancellationShield { await diagnostics(stderr.chunks) }
                let value = failures.isEmpty ? await body(execution.processIdentifier, stdout.chunks) : nil
                stop.resolve(true)
                return (value: value, diagnostics: await read, exit: await exit.wait().mapError(ProcessError.system), failures: failures)
            })
        let (value, read, exit, admission) = try ProcessError.require(outcome, or: run.failure ?? .cancelled)
        let failures = admission + [run.success?.closureResult.failure, exit.failure, run.failure].compactMap(\.self)
        let status = run.map { run in run.terminationStatus }.flatMapError { _ in exit }
        return (value, read, try status.get(), failures)
    }

    // --- [EXECUTION]

    package func admit() throws(ProcessError) {
        try ProcessError.checkCancellation()
        try ProcessError.require((platformOptions.processGroupID ?? 0) >= 0, .system(.invalidArgument))
    }

    private func scoped(cancellingWhen isCancelled: @escaping @Sendable () -> Bool) -> Self {
        var copy = self
        let configure = unsafe platformOptions.preSpawnProcessConfigurator
        unsafe copy.platformOptions.preSpawnProcessConfigurator = { attributes, actions in
            try CancellationError.require(!isCancelled(), .cancelled)
            try unsafe configure?(&attributes, &actions)
            try CancellationError.require(!isCancelled(), .cancelled)
        }
        let leaderProbe: [TeardownStep] =
            switch platformOptions.group {
            case .own: []
            case .shared: platformOptions.teardownSequence.prefix(1).map { _ in .send(signal: Signal(rawValue: 0), allowedDurationToNextStep: .zero) }
            }
        copy.platformOptions.teardownSequence += leaderProbe
        return copy
    }

    private func capture<Input: InputProtocol, Output: OutputProtocol>(
        _ output: Output, input: Input, errorLimit: Int, accepting accepts: (TerminationStatus) -> Bool
    ) async throws(ProcessError) -> Output.OutputType {
        try admit()
        let error = StringOutput<UTF8>.string(limit: max(0, errorLimit))
        switch platformOptions.group {
        case .shared where Output.self != SequenceOutput.self:
            let run = try await ProcessError.catching { try await Subprocess.run(scoped(cancellingWhen: { Task.isCancelled }), input: input, output: output, error: error) }
            try ProcessError.checkCancellation()
            try require(accepts(run.terminationStatus), for: run)
            return run.standardOutput
        case .own, .shared:
            return try await execute(input: input, output: output, error: error, accepting: accepts) { execution async throws(ProcessError) in
                let stream = execution as? Execution<Input, SequenceOutput, StringOutput<UTF8>>
                try await stream?.finishInput()
                try await stream?.standardOutput.mapError(ProcessError.init(_:)).forEach { _ async throws(ProcessError) in try ProcessError.checkCancellation() }
                return ((), .drained)
            }.standardOutput
        }
    }

    private func execute<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool, pipes: [ChunkReader] = [],
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> (value: Value, completion: Completion)
    ) async throws(ProcessError) -> (
        processIdentifier: ProcessIdentifier, terminationStatus: TerminationStatus, standardOutput: Output.OutputType, standardError: ErrorOutput.OutputType, closureResult: Value
    ) {
        let (outcome, launched) = await supervise(input: input, output: output, error: error, pipes: pipes) { execution, exit, stop in
            let read = await Result { () async throws(ProcessError) in
                try ProcessError.require(!pipes.isEmpty || !Task.isCancelled, .cancelled)
                return try await body(execution)
            }
            let accepted = await Result { () async throws(ProcessError) in
                let status = try await execution.ending(read.success?.completion ?? .answer, exit: exit, stop: stop)
                return try status.map { status throws(ProcessError) in
                    try ProcessError.checkCancellation()
                    let isAccepted = accepts(status)
                    stop.resolve(!isAccepted)
                    return isAccepted
                } ?? true
            }
            return (value: read.map { read in read.value }, accepted: accepted)
        }
        let (value, accepted) = try ProcessError.require(outcome, or: launched.failure ?? .cancelled)
        let closureResult = try value.get()
        try ProcessError.checkCancellation()
        let isAccepted = try accepted.get()
        let run = try launched.get()
        try run.closureResult.get()
        try require(isAccepted, for: run)
        return (run.processIdentifier, run.terminationStatus, run.standardOutput, run.standardError, closureResult)
    }

    private func supervise<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, pipes: [ChunkReader], beforeShutdown: (@Sendable () async -> Void)? = nil,
        _ work: (Execution<Input, Output, ErrorOutput>, Deferred<TerminationStatus, Errno>, Deferred<Bool, Never>) async -> Value
    ) async -> (value: Value?, run: Result<ExecutionResult<Result<Void, ProcessError>, Output, ErrorOutput>, ProcessError>) {
        let (started, start) = AsyncStream<Execution<Input, Output, ErrorOutput>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let stop = Deferred<Bool, Never>()
        let released = Deferred<Void, Never>()
        return await withTaskCancellationHandler {
            let prepared = scoped(cancellingWhen: { stop.isResolved })
            async let launched = prepared.launch(input: input, output: output, error: error, start: start, stop: stop, released: released, beforeShutdown: beforeShutdown)
            async let handoff = withTaskCancellationShield { await started.first { _ in true } }
            let value: Value?
            switch await handoff {
            case nil: value = nil
            case let execution?:
                let watch = TerminationStatus.observe(execution.processIdentifier, finishing: pipes, reportingExitSeparately: beforeShutdown != nil)
                value = await work(execution, watch.exit, stop)
                await watch.end()
            }
            await withTaskCancellationShield { await pipes.async.forEach { pipe in await pipe.close() } }
            released.resolve()
            return (value, await launched)
        } onCancel: {
            stop.resolve(true)
        }
    }

    @concurrent private func launch<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol>(
        input: Input, output: Output, error: ErrorOutput, start: AsyncStream<Execution<Input, Output, ErrorOutput>>.Continuation, stop: Deferred<Bool, Never>, released: Deferred<Void, Never>,
        beforeShutdown: (@Sendable () async -> Void)?
    ) async -> Result<ExecutionResult<Result<Void, ProcessError>, Output, ErrorOutput>, ProcessError> {
        defer { start.finish() }
        return await withTaskCancellationShield {
            await Result { () async throws(ProcessError) in
                try ProcessError.require(!stop.isResolved, .cancelled)
                return try await ProcessError.catching {
                    try await Subprocess.run(self, input: input, output: output, error: error) { execution in
                        start.yield(execution)
                        let shutdown = await stop.wait().get() ? execution : nil
                        await beforeShutdown?()
                        let result = await Result { () async throws(ProcessError) -> Void in try await shutdown?.shutDown(using: platformOptions) }
                        _ = await released.wait()
                        return result
                    }
                }
            }
        }
    }

    private func require<Value, Output, ErrorOutput>(_ accepted: Bool, for result: ExecutionResult<Value, Output, ErrorOutput>) throws(ProcessError) {
        var diagnostics: String {
            switch result.standardError {
            case let text as String: text
            case let bytes as any Collection<UInt8>: String(decoding: bytes, as: UTF8.self)
            case let bytes as any Sequence<UInt8>: String(decoding: Array(bytes), as: UTF8.self)
            default: ""
            }
        }
        try ProcessError.require(accepted, .exit(executable, result.terminationStatus, standardError: diagnostics))
    }
}

private struct OutputPipe: ~Copyable {
    let reader: ChunkReader
    let destination: FileDescriptorOutput
    private var writer: OwnedFileDescriptor?

    init() throws(Errno) {
        let ends = try FileDescriptor.pipe(options: .closeOnExec)
        let owner = OwnedFileDescriptor(ends.writeEnd)
        reader = try ChunkReader(pipe: OwnedFileDescriptor(ends.readEnd))
        destination = .fileDescriptor(ends.writeEnd, closeAfterSpawningProcess: false)
        writer = consume owner
    }

    mutating func closeWriter() -> ProcessError? { Errno.failure { () throws(Errno) in try writer.take()?.close() }.map(ProcessError.system) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Execution {
    fileprivate func ending(_ completion: Configuration.Completion, exit: Deferred<TerminationStatus, Errno>, stop: Deferred<Bool, Never>) async throws(ProcessError) -> TerminationStatus? {
        let status: Result<TerminationStatus?, Errno> =
            switch completion {
            case .prefix: exit.result?.map(Optional.some) ?? Result { () throws(Errno) in try TerminationStatus.pending(for: processIdentifier) }
            case .answer, .drained: .success(nil)
            }
        switch status {
        case .failure(let cause): stop.resolve(cause != .noChildProcess)
        case .success(nil) where completion != .drained: stop.resolve(true)
        default: break
        }
        let finished = await Result(catching: finishInput)
        do throws(ProcessError) {
            let reported = try status.mapError(ProcessError.system).get()
            try finished.get()
            return try await completion == .drained ? exit.wait().mapError(ProcessError.system).get() : reported
        } catch {
            stop.resolve(error[case: \.system] != .noChildProcess)
            throw error
        }
    }

    fileprivate func finishInput() async throws(ProcessError) {
        let writer = (self as? Execution<CustomWriteInput, Output, Error>)?.standardInputWriter
        _ = try await ProcessError.catching { try await withTaskCancellationShield { try await writer?.finish() } }
    }

    fileprivate func shutDown(using options: PlatformOptions) async throws(ProcessError) {
        func pending() -> Result<TerminationStatus?, Errno> { Result { () throws(Errno) in try TerminationStatus.pending(for: processIdentifier) } }
        let first = pending()
        let latest: Result<TerminationStatus?, Errno>
        switch first {
        case .failure(.noChildProcess): return
        case .success(.some): latest = first
        default:
            await teardown(using: options.teardownSequence)
            latest = options.group == .own ? pending() : first
        }
        let group = options.group == .own && latest.failure != .noChildProcess ? SubprocessError.failure(of: killRemainingProcessGroup) : nil
        try (first.failure ?? latest.failure).flatMap { cause in cause == .noChildProcess ? nil : ProcessError.system(cause) }?.raise()
        try group.map(ProcessError.subprocess)?.raise()
    }

    private func killRemainingProcessGroup() throws(SubprocessError) {
        do throws(SubprocessError) { try send(signal: .kill, toProcessGroup: true) } catch {
            switch error.underlyingError {
            case .noSuchProcess: ()
            case .notPermitted where ProcessInstance.groupHasExited(processIdentifier.value): ()
            default: throw error
            }
        }
    }
}
