internal import AsyncAlgorithms
public import Concurrency
internal import Darwin
internal import Encoding
public import Files
public import Foundation
public import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Configuration {
    private enum Completion {
        case drained
        case prefix
        case answer
    }

    private enum Disposition {
        case release
        case terminate
    }

    public static let outputByteLimit = 1 << 20

    // --- [INVOCATION]

    @discardableResult public func output<Output: OutputProtocol>(
        _ output: Output = StringOutput<UTF8>.string(limit: Configuration.outputByteLimit), input: some InputProtocol = .none, errorLimit: Int = Configuration.outputByteLimit,
        within timeout: Duration? = nil, clock: some Clock<Duration> = SuspendingClock(), accepting accepts: @escaping @Sendable (TerminationStatus) -> Bool = { status in status.isSuccess }
    ) async throws(ProcessError) -> Output.OutputType {
        try await ProcessError.withDeadline(in: timeout, clock: clock) { () async throws(ProcessError) in try await capture(output, input: input, errorLimit: errorLimit, accepting: accepts) }
    }

    public func lines<Value: Sendable>(
        input: some InputProtocol = .none, separatedBy separator: SubprocessOutputSequence.StringSequence<UTF8>.Separator = .unicodeScalarSequence(["\n"]),
        maxLineBytes: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        _ body: (any AsyncSequence<String, ProcessError> & Sendable) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> Value {
        try admit()
        try ProcessError.require(maxLineBytes >= 0 && errorLimit >= 0, .system(.invalidArgument))
        return try await execute(input: input, output: .sequence, error: .string(limit: errorLimit), accepting: accepts, closingInputBeforeReading: true) { execution async throws(ProcessError) in
            let end = Deferred<Void, Never>()
            let lines = execution.standardOutput.strings(separatedBy: separator, bufferingPolicy: .maxLineLength(maxLineBytes))
            let exhausted = AsyncThrowingStream<String, any Error> {
                (Task.isCancelled ? nil : end)?.resolve()
                return nil
            }
            let value = try await body(chain(lines, exhausted).mapError(ProcessError.init(_:)).singleReader())
            return (value, end.isResolved ? .drained : .answer)
        }.closureResult
    }

    public func lines<Value: Sendable>(
        input: some InputProtocol = .none, separatedBy separator: SubprocessOutputSequence.StringSequence<UTF8>.Separator = .unicodeScalarSequence(["\n"]),
        maxLineBytes: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit, within timeout: Duration?, clock: some Clock<Duration> = SuspendingClock(),
        accepting accepts: @escaping @Sendable (TerminationStatus) -> Bool = { status in status.isSuccess },
        _ body: @escaping @Sendable (any AsyncSequence<String, ProcessError> & Sendable) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> Value {
        try await ProcessError.withDeadline(in: timeout, clock: clock) { () async throws(ProcessError) in
            try await lines(input: input, separatedBy: separator, maxLineBytes: maxLineBytes, errorLimit: errorLimit, accepting: accepts, body)
        }
    }

    @discardableResult public func run<Input: InputProtocol, Value: Sendable>(
        input: Input, output _: SequenceOutput = .sequence, error _: SequenceOutput = .sequence, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess },
        body: ((execution: Execution<Input, FileDescriptorOutput, FileDescriptorOutput>, standardOutput: ThrowingStream<Data, Errno>, standardError: ThrowingStream<Data, Errno>))
            async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> (processIdentifier: ProcessIdentifier, terminationStatus: TerminationStatus, standardOutput: Void, standardError: Void, closureResult: Value) {
        try admit()
        return try await OutputPipe.withPair { output, error async throws(ProcessError) in
            let (stdout, stderr) = (output.reader, error.reader)
            return try await execute(input: input, output: output.destination, error: error.destination, accepting: accepts, pipes: (stdout, stderr)) { execution async throws(ProcessError) in
                try [output.closeWriter(), error.closeWriter()].compactMap(\.self).first?.raise()
                try ProcessError.checkCancellation()
                let value = try await body((execution, stdout.chunks, stderr.chunks))
                return (value, stdout.exhausted && stderr.exhausted ? .drained : .prefix)
            }
        }
    }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool = { status in status.isSuccess }, streamsExhausted: (Value) -> Bool = { _ in false },
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> (
        processIdentifier: ProcessIdentifier, terminationStatus: TerminationStatus, standardOutput: Output.OutputType, standardError: ErrorOutput.OutputType, closureResult: Value
    ) {
        try admit()
        try ProcessError.require(output.hasValidLimit && error.hasValidLimit, .system(.invalidArgument))
        return try await execute(input: input, output: output, error: error, accepting: accepts) { execution async throws(ProcessError) in
            let value = try await body(execution)
            let isStreaming = Output.self == SequenceOutput.self || ErrorOutput.self == SequenceOutput.self
            return (value, isStreaming && !streamsExhausted(value) ? .prefix : .drained)
        }
    }

    // --- [SESSIONS]

    public func session<Value: Sendable, Diagnostics: Sendable>(
        exitGrace: Duration, diagnostics: @escaping @Sendable (ThrowingStream<Data, Errno>) async -> Diagnostics,
        _ body: (ProcessIdentifier, StandardInputWriter, ThrowingStream<Data, Errno>) async -> Value
    ) async throws(ProcessError) -> (value: Value?, diagnostics: Diagnostics, status: TerminationStatus, failures: [ProcessError]) {
        try await session(input: .inputWriter, exitGrace: exitGrace, diagnostics: diagnostics) { execution, chunks in await body(execution.processIdentifier, execution.standardInputWriter, chunks) }
    }

    public func session<Value: Sendable, Diagnostics: Sendable>(
        input: consuming OwnedFileDescriptor, closingInput: @escaping @Sendable () async -> Void = {}, exitGrace: Duration,
        diagnostics: @escaping @Sendable (ThrowingStream<Data, Errno>) async -> Diagnostics, _ body: (ProcessIdentifier, ThrowingStream<Data, Errno>) async -> Value
    ) async throws(ProcessError) -> (value: Value?, diagnostics: Diagnostics, status: TerminationStatus, failures: [ProcessError]) {
        let reading = FileDescriptorInput.fileDescriptor(input.descriptor, closeAfterSpawningProcess: false)
        var input: OwnedFileDescriptor? = consume input
        defer {
            let unclaimed = input == nil ? nil : closingInput
            _ = input.take()
            await withTaskCancellationShield { await unclaimed?() }
        }
        return try await session(
            input: reading, spawned: { Errno.failure { () throws(Errno) in try input.take()?.close() }.map(ProcessError.system) }, closingInput: closingInput, exitGrace: exitGrace,
            diagnostics: diagnostics, { execution, chunks in await body(execution.processIdentifier, chunks) })
    }

    private func session<Input: InputProtocol, Value: Sendable, Diagnostics: Sendable>(
        input: Input, spawned: () -> ProcessError? = { nil }, closingInput: @escaping @Sendable () async -> Void = {}, exitGrace: Duration,
        diagnostics: @escaping @Sendable (ThrowingStream<Data, Errno>) async -> Diagnostics,
        _ body: (Execution<Input, FileDescriptorOutput, FileDescriptorOutput>, ThrowingStream<Data, Errno>) async -> Value
    ) async throws(ProcessError) -> (value: Value?, diagnostics: Diagnostics, status: TerminationStatus, failures: [ProcessError]) {
        try admit()
        let (outcome, run) = try await OutputPipe.withPair { output, error in
            let (stdout, stderr) = (output.reader, error.reader)
            return await supervise(input: input, output: output.destination, error: error.destination, pipes: (stdout, stderr), session: true) { execution, exit, stop in
                let failures = [spawned(), output.closeWriter(), error.closeWriter()].compactMap(\.self)
                async let read = withTaskCancellationShield { await diagnostics(stderr.chunks) }
                let finished = Deferred<Void, Never>()
                async let closed: Void = {
                    _ = await finished.outcome()
                    await withTaskCancellationShield {
                        await closingInput()
                        await stdout.close()
                    }
                }()
                let value = failures.isEmpty && !Task.isCancelled ? await body(execution, stdout.chunks) : nil
                let inputFailure = await ProcessError.failure(of: execution.finishInput)
                finished.resolve()
                await closed
                _ = await Task.withDeadline(in: exitGrace, clock: ContinuousClock()) { await exit.outcome() }
                stop.resolve(.terminate)
                return (value: value, diagnostics: await read, exit: await exit.wait().mapError(ProcessError.system), failures: failures, inputFailure: inputFailure)
            }
        }
        let (value, read, exit, admission, inputFailure) = try ProcessError.require(outcome, or: run.failure ?? .cancelled)
        let failures = admission + [Task.isCancelled ? .cancelled : nil, inputFailure, exit.failure, run.success?.closureResult, run.failure].compactMap(\.self)
        let status = try run.map(\.terminationStatus).flatMapError { _ in exit }.get()
        return (value, read, status, failures)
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
        copy.platformOptions.teardownSequence += platformOptions.teardownSequence.isEmpty ? [] : [.send(signal: Signal(rawValue: 0), allowedDurationToNextStep: .zero)]
        return copy
    }

    private func capture<Input: InputProtocol, Output: OutputProtocol>(
        _ output: Output, input: Input, errorLimit: Int, accepting accepts: (TerminationStatus) -> Bool
    ) async throws(ProcessError) -> Output.OutputType {
        try admit()
        try ProcessError.require(output.hasValidLimit && errorLimit >= 0, .system(.invalidArgument))
        let error = StringOutput<UTF8>.string(limit: errorLimit)
        switch platformOptions.group {
        case .shared where Output.self != SequenceOutput.self:
            let run = try await ProcessError.catching { try await Subprocess.run(scoped(cancellingWhen: { Task.isCancelled }), input: input, output: output, error: error) }
            try ProcessError.checkCancellation()
            let accepted = accepts(run.terminationStatus)
            try ProcessError.checkCancellation()
            try require(accepted, for: run)
            return run.standardOutput
        case .own, .shared:
            return try await execute(input: input, output: output, error: error, accepting: accepts, closingInputBeforeReading: true) { execution async throws(ProcessError) in
                let stream = execution as? Execution<Input, SequenceOutput, StringOutput<UTF8>>
                let drained = try await ProcessError.catching { try await stream?.standardOutput.allSatisfy { _ in !Task.isCancelled } ?? true }
                return ((), drained ? .drained : .answer)
            }.standardOutput
        }
    }

    private func execute<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: (TerminationStatus) -> Bool, pipes: (stdout: ChunkReader, stderr: ChunkReader)? = nil,
        closingInputBeforeReading: Bool = false, body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> (value: Value, completion: Completion)
    ) async throws(ProcessError) -> (
        processIdentifier: ProcessIdentifier, terminationStatus: TerminationStatus, standardOutput: Output.OutputType, standardError: ErrorOutput.OutputType, closureResult: Value
    ) {
        let (outcome, launched) = await supervise(input: input, output: output, error: error, pipes: pipes) { execution, exit, stop in
            let read = await Result { () async throws(ProcessError) in
                try ProcessError.require(pipes != nil || !Task.isCancelled, .cancelled)
                try await (closingInputBeforeReading ? execution : nil)?.finishInput()
                return try await body(execution)
            }
            let accepted = await Result { () async throws(ProcessError) in
                let completion = read.success?.completion ?? .answer
                let pending: Result<TerminationStatus?, Errno> =
                    switch completion {
                    case .prefix: exit.result?.map(Optional.some) ?? Result { () throws(Errno) in try TerminationStatus.pending(for: execution.processIdentifier) }
                    case .answer, .drained: .success(nil)
                    }
                (completion != .drained && pending == .success(nil) ? stop : nil)?.resolve(.terminate)
                let failure = closingInputBeforeReading ? nil : await ProcessError.failure(of: execution.finishInput)
                let reported = try pending.mapError(ProcessError.system).get()
                try failure?.raise()
                let status = try await completion == .drained ? exit.wait().mapError(ProcessError.system).get() : reported
                try ProcessError.checkCancellation()
                return status.map(accepts) ?? true
            }
            switch accepted {
            case .failure(.system(.noChildProcess)): stop.resolve(.release)
            case .success(let allowed) where allowed: break
            default: stop.resolve(.terminate)
            }
            return (read, accepted)
        }
        let (read, accepted) = try ProcessError.require(outcome, or: launched.failure ?? .cancelled)
        let closureResult = try read.get().value
        try ProcessError.checkCancellation()
        let isAccepted = try accepted.get()
        let run = try launched.get()
        try require(isAccepted, for: run)
        try run.closureResult?.raise()
        return (run.processIdentifier, run.terminationStatus, run.standardOutput, run.standardError, closureResult)
    }

    private func supervise<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, pipes: (stdout: ChunkReader, stderr: ChunkReader)?, session: Bool = false,
        _ work: (Execution<Input, Output, ErrorOutput>, Deferred<TerminationStatus, Errno>, Deferred<Disposition, Never>) async -> Value
    ) async -> (value: Value?, run: Result<ExecutionResult<ProcessError?, Output, ErrorOutput>, ProcessError>) {
        let start = Deferred<Execution<Input, Output, ErrorOutput>?, Never>()
        let stop = Deferred<Disposition, Never>()
        let released = Deferred<Void, Never>()
        return await withTaskCancellationHandler {
            let prepared = scoped(cancellingWhen: { stop.isResolved })
            async let launched = withTaskCancellationShield { await prepared.launch(input: input, output: output, error: error, start: start, stop: stop, released: released) }
            let value: Value?
            switch await start.wait().get() {
            case nil:
                value = nil
                await pipes?.stdout.close()
            case let execution?:
                let watch = TerminationStatus.observe(execution.processIdentifier, finishing: pipes.map { [$0.stdout, $0.stderr] } ?? [], reportingExitSeparately: session)
                value = await work(execution, watch.exit, stop)
                await watch.end()
                await (session ? nil : pipes?.stdout)?.close()
            }
            await pipes?.stderr.close()
            released.resolve()
            stop.resolve(Task.isCancelled ? .terminate : .release)
            return (value, await launched)
        } onCancel: {
            stop.resolve(.terminate)
        }
    }

    @concurrent private func launch<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol>(
        input: Input, output: Output, error: ErrorOutput, start: Deferred<Execution<Input, Output, ErrorOutput>?, Never>, stop: Deferred<Disposition, Never>, released: Deferred<Void, Never>
    ) async -> Result<ExecutionResult<ProcessError?, Output, ErrorOutput>, ProcessError> {
        defer { start.resolve(nil) }
        return await Result { () async throws(ProcessError) in
            try ProcessError.require(!stop.isResolved, .cancelled)
            return try await ProcessError.catching {
                var process = self
                process.platformOptions.teardownSequence = []
                return try await Subprocess.run(process, input: input, output: output, error: error) { execution in
                    start.resolve(execution)
                    let shutdown = await stop.wait().get() == .terminate ? execution : nil
                    let failure = await ProcessError.failure { () async throws(ProcessError) in try await shutdown?.shutDown(using: platformOptions) }
                    _ = await released.wait()
                    return failure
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

    private init() throws(Errno) {
        let ends = try FileDescriptor.pipe(options: [.closeOnExec, .closeOnFork])
        let reading = OwnedFileDescriptor(ends.readEnd)
        let owner = OwnedFileDescriptor(ends.writeEnd)
        _ = try fileCall { fcntl(owner.descriptor.rawValue, F_SETFD, FD_CLOEXEC) }
        reader = try ChunkReader(pipe: reading)
        destination = .fileDescriptor(ends.writeEnd, closeAfterSpawningProcess: false)
        writer = consume owner
    }

    static func withPair<Value>(_ body: (inout Self, inout Self) async throws(ProcessError) -> Value) async throws(ProcessError) -> Value {
        var output = try ProcessError.catching { try Self() }
        switch Result(catching: Self.init) {
        case .success(var diagnostics): return try await body(&output, &diagnostics)
        case .failure(let error):
            await output.reader.close()
            throw .system(error)
        }
    }

    mutating func closeWriter() -> ProcessError? { Errno.failure { () throws(Errno) in try writer.take()?.close() }.map(ProcessError.system) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OutputProtocol { fileprivate var hasValidLimit: Bool { OutputType.self == Void.self || maxSize >= 0 } }

extension Execution {
    fileprivate func finishInput() async throws(ProcessError) {
        let writer = (self as? Execution<CustomWriteInput, Output, Error>)?.standardInputWriter
        do throws(SubprocessError) { try await withTaskCancellationShield { () async throws(SubprocessError) -> Void in try await writer?.finish() } } catch { throw .subprocess(error) }
    }

    fileprivate func shutDown(using options: PlatformOptions) async throws(ProcessError) {
        let pending = Result { () throws(Errno) in try TerminationStatus.pending(for: processIdentifier) }
        switch pending {
        case .failure(.noChildProcess): return
        case .success(.some): break
        default: await teardown(using: options.teardownSequence)
        }
        let group = options.group == .own ? await ProcessError.failure(of: killRemainingProcessGroup) : nil
        try pending.failure.map(ProcessError.system)?.raise()
        try group?.raise()
    }

    private func killRemainingProcessGroup() async throws(ProcessError) {
        let group = processIdentifier.value
        try await ProcessExit.awaitGroup(group) { () throws(ProcessError) in
            do throws(SubprocessError) { try send(signal: .kill, toProcessGroup: true) } catch {
                switch error.underlyingError {
                case .noSuchProcess: return
                case .notPermitted:
                    let members = try ProcessError.catching(ProcessInstance.living(inGroup: group), as: ProcessError.system)
                    try ProcessError.require(members.isEmpty, .subprocess(error))
                default: throw .subprocess(error)
                }
            }
        }
    }
}
