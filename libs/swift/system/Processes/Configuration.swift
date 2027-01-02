internal import Algorithms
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

    public static let outputByteLimit = SequenceOutput.sequence.maxSize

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
                end.resolve()
                return nil
            }
            let value = try await body(chain(lines, exhausted).mapError(ProcessError.init(_:)).singleReader())
            return (value, end.isResolved && !Task.isCancelled ? .drained : .answer)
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
                let handoff = try await Self.handoff(output: output.closeWriter(), error: error.closeWriter()) { () async throws(ProcessError) in
                    try await body((execution, stdout.chunks, stderr.chunks))
                }
                let value = try handoff.mapError { $0.errors.first ?? $0 }.get()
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

    package struct Session<Value: Sendable, Diagnostics: Sendable>: Sendable {
        package let value: Value?
        package let diagnostics: Diagnostics
        package let status: TerminationStatus?
        package let handoff: [ProcessError]
        package let cleanup: [ProcessError]
        package let outer: ProcessError?

        func completed() throws(ProcessError) -> (value: Value?, diagnostics: Diagnostics, status: TerminationStatus, failures: [ProcessError]) {
            let failures = handoff + cleanup + (outer?.errors ?? [])
            let observed = try ProcessError.require(status, or: ProcessError(failures) ?? .cancelled)
            return (value, diagnostics, observed, failures.isEmpty && Task.isCancelled ? [.cancelled] : failures)
        }
    }

    static func handoff<Value: Sendable, Failure: Error>(
        input: ProcessError? = nil, output: @autoclosure () -> ProcessError?, error: @autoclosure () -> ProcessError?, _ body: () async throws(Failure) -> Value
    ) async throws(Failure) -> Result<Value, ProcessError> {
        switch ProcessError([input, output(), error()]) {
        case let failure?: .failure(failure)
        case nil where Task.isCancelled: .failure(.cancelled)
        case nil: .success(try await body())
        }
    }

    public func session<Value: Sendable, Diagnostics: Sendable>(
        exitGrace: Duration, diagnostics: @escaping @Sendable (ThrowingStream<Data, Errno>) async -> Diagnostics,
        _ body: (ProcessIdentifier, StandardInputWriter, ThrowingStream<Data, Errno>) async -> Value
    ) async throws(ProcessError) -> (value: Value?, diagnostics: Diagnostics, status: TerminationStatus, failures: [ProcessError]) {
        try await session(input: .inputWriter, exitGrace: exitGrace, diagnostics: diagnostics) { execution, chunks in await body(execution.processIdentifier, execution.standardInputWriter, chunks) }
            .completed()
    }

    public func session<Value: Sendable, Diagnostics: Sendable>(
        input: consuming OwnedFileDescriptor, closingInput: @escaping @Sendable () async -> Void = {}, exitGrace: Duration,
        diagnostics: @escaping @Sendable (ThrowingStream<Data, Errno>) async -> Diagnostics, _ body: (ProcessIdentifier, ThrowingStream<Data, Errno>) async -> Value
    ) async throws(ProcessError) -> (value: Value?, diagnostics: Diagnostics, status: TerminationStatus, failures: [ProcessError]) {
        try await exchange(input: input, closingInput: closingInput, exitGrace: exitGrace, diagnostics: diagnostics, body).completed()
    }

    package func exchange<Value: Sendable, Diagnostics: Sendable>(
        input: consuming OwnedFileDescriptor, closingInput: @escaping @Sendable () async -> Void, exitGrace: Duration,
        diagnostics: @escaping @Sendable (ThrowingStream<Data, Errno>) async -> Diagnostics, _ body: (ProcessIdentifier, ThrowingStream<Data, Errno>) async -> Value
    ) async throws(ProcessError) -> Session<Value, Diagnostics> {
        let reading = FileDescriptorInput.fileDescriptor(input.descriptor, closeAfterSpawningProcess: false)
        var input: OwnedFileDescriptor? = consume input
        var cleanup: (@Sendable () async -> Void)? = closingInput
        defer {
            let unclaimed = cleanup.take()
            _ = input.take()
            await withTaskCancellationShield { await unclaimed?() }
        }
        return try await session(
            input: reading,
            spawned: {
                cleanup = nil
                return Errno.failure { () throws(Errno) in try input.take()?.close() }.map(ProcessError.system)
            }, closingInput: closingInput, exitGrace: exitGrace, diagnostics: diagnostics, { execution, chunks in await body(execution.processIdentifier, chunks) })
    }

    private func session<Input: InputProtocol, Value: Sendable, Diagnostics: Sendable>(
        input: Input, spawned: () -> ProcessError? = { nil }, closingInput: @escaping @Sendable () async -> Void = {}, exitGrace: Duration,
        diagnostics: @escaping @Sendable (ThrowingStream<Data, Errno>) async -> Diagnostics,
        _ body: (Execution<Input, FileDescriptorOutput, FileDescriptorOutput>, ThrowingStream<Data, Errno>) async -> Value
    ) async throws(ProcessError) -> Session<Value, Diagnostics> {
        try admit()
        let (outcome, run, shutdown) = try await OutputPipe.withPair { output, error in
            let (stdout, stderr) = (output.reader, error.reader)
            return await supervise(input: input, output: output.destination, error: error.destination, pipes: (stdout, stderr), session: true) { execution, exit, stop in
                async let read = withTaskCancellationShield { await diagnostics(stderr.chunks) }
                let finished = Deferred<Void, Never>()
                async let closed: Void = {
                    _ = await finished.outcome()
                    await withTaskCancellationShield {
                        await closingInput()
                        await stdout.close()
                    }
                }()
                let exchange = await Self.handoff(input: spawned(), output: output.closeWriter(), error: error.closeWriter()) { await body(execution, stdout.chunks) }
                let inputFailure = await ProcessError.failure(of: execution.finishInput)
                finished.resolve()
                await closed
                _ = await Task.withDeadline(in: exitGrace, clock: ContinuousClock()) { await exit.outcome() }
                stop.resolve(.terminate)
                return (value: exchange.success, diagnostics: await read, exit: await exit.wait().mapError(ProcessError.system), refusal: exchange.failure, inputFailure: inputFailure)
            }
        }
        let (value, read, exit, refusal, inputFailure) = try ProcessError.require(outcome, or: run.failure ?? .cancelled)
        return Session(
            value: value, diagnostics: read, status: run.success?.terminationStatus ?? exit.success, handoff: refusal?.errors ?? [],
            cleanup: ProcessError([inputFailure, shutdown, exit.failure])?.errors ?? [], outer: run.failure)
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
        let (outcome, launched, shutdown) = await supervise(input: input, output: output, error: error, pipes: pipes) { execution, exit, stop in
            var finish: (() async throws(ProcessError) -> Void)? = execution.finishInput
            let before = closingInputBeforeReading ? finish.take() : nil
            let read = await Result { () async throws(ProcessError) in
                try ProcessError.require(pipes != nil || !Task.isCancelled, .cancelled)
                try await before?()
                return try await body(execution)
            }
            let accepted = await Result { () async throws(ProcessError) in
                let completion = read.success?.completion ?? .answer
                let status: TerminationStatus?
                switch completion {
                case .drained:
                    try await finish?()
                    status = try await exit.wait().mapError(ProcessError.system).get()
                case .answer, .prefix:
                    let observed: Result<TerminationStatus?, Errno> =
                        completion == .answer ? .success(nil) : exit.result?.map(Optional.some) ?? Result { () throws(Errno) in try TerminationStatus.pending(for: execution.processIdentifier) }
                    switch observed {
                    case .success(nil):
                        stop.resolve(.terminate)
                        status = nil
                    case .success(let reported?): status = reported
                    case .failure(let error):
                        _ = try? await finish?()
                        throw .system(error)
                    }
                    try await finish?()
                }
                try ProcessError.checkCancellation()
                return status.map(accepts) ?? true
            }
            let disposition: Disposition =
                switch accepted {
                case .failure(.system(.noChildProcess)), .success(true): .release
                case .success(false), .failure: .terminate
                }
            stop.resolve(disposition)
            return (read, accepted)
        }
        let (read, accepted) = try ProcessError.require(outcome, or: launched.failure ?? .cancelled)
        let closureResult = try read.get().value
        try ProcessError.checkCancellation()
        let isAccepted = try accepted.get()
        let run = try launched.get()
        try require(isAccepted, for: run)
        try shutdown?.raise()
        return (run.processIdentifier, run.terminationStatus, run.standardOutput, run.standardError, closureResult)
    }

    private func supervise<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, pipes: (stdout: ChunkReader, stderr: ChunkReader)?, session: Bool = false,
        _ work: (Execution<Input, Output, ErrorOutput>, Deferred<TerminationStatus, Errno>, Deferred<Disposition, Never>) async -> Value
    ) async -> (value: Value?, run: Result<ExecutionResult<Void, Output, ErrorOutput>, ProcessError>, shutdown: ProcessError?) {
        let start = Deferred<Execution<Input, Output, ErrorOutput>?, Never>()
        let stop = Deferred<Disposition, Never>()
        let released = Deferred<Void, Never>()
        return await withTaskCancellationHandler {
            let prepared = scoped(cancellingWhen: { stop.isResolved })
            async let launched = withTaskCancellationShield { await prepared.launch(input: input, output: output, error: error, start: start, stop: stop, released: released) }
            let value: Value?
            switch await start.wait().get() {
            case nil: value = nil
            case let execution?:
                let watch = TerminationStatus.observe(execution.processIdentifier, finishing: pipes.map { [$0.stdout, $0.stderr] } ?? [], reportingExitSeparately: session)
                value = await work(execution, watch.exit, stop)
                await watch.end()
            }
            await pipes?.stdout.close()
            await pipes?.stderr.close()
            released.resolve()
            stop.resolve(Task.isCancelled ? .terminate : .release)
            let (run, shutdown) = await launched
            return (value, run, shutdown)
        } onCancel: {
            stop.resolve(.terminate)
        }
    }

    @concurrent private func launch<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol>(
        input: Input, output: Output, error: ErrorOutput, start: Deferred<Execution<Input, Output, ErrorOutput>?, Never>, stop: Deferred<Disposition, Never>, released: Deferred<Void, Never>
    ) async -> (Result<ExecutionResult<Void, Output, ErrorOutput>, ProcessError>, ProcessError?) {
        defer { start.resolve(nil) }
        var failure: ProcessError?
        let run = await Result { () async throws(ProcessError) -> ExecutionResult<Void, Output, ErrorOutput> in
            try ProcessError.require(!stop.isResolved, .cancelled)
            return try await ProcessError.catching {
                var process = self
                process.platformOptions.teardownSequence = []
                return try await Subprocess.run(process, input: input, output: output, error: error) { execution in
                    start.resolve(execution)
                    failure =
                        switch await stop.wait().get() {
                        case .release: nil
                        case .terminate: await ProcessError.failure { () async throws(ProcessError) in try await execution.shutDown(using: platformOptions) }
                        }
                    _ = await released.wait()
                }
            }
        }
        return (run, failure)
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

// --- [EXECUTION]

extension OutputProtocol { fileprivate var hasValidLimit: Bool { OutputType.self == Void.self || maxSize >= 0 } }

extension Execution {
    fileprivate func finishInput() async throws(ProcessError) {
        let writer = (self as? Execution<CustomWriteInput, Output, Error>)?.standardInputWriter
        do throws(SubprocessError) { try await withTaskCancellationShield { () async throws(SubprocessError) -> Void in try await writer?.finish() } } catch { throw .subprocess(error) }
    }

    fileprivate func shutDown(using options: PlatformOptions) async throws(ProcessError) {
        let pending = Result { () throws(Errno) in try TerminationStatus.pending(for: processIdentifier) }
        func finishGroup() async -> ProcessError? {
            switch options.group {
            case .shared: nil
            case .own: await ProcessError.failure(of: killRemainingProcessGroup)
            }
        }
        switch pending {
        case .failure(.noChildProcess): return
        case .success(.some): try await finishGroup()?.raise()
        case .success(nil), .failure:
            await teardown(using: options.teardownSequence)
            let group = await finishGroup()
            try ProcessError([group, pending.failure.map(ProcessError.system)])?.raise()
        }
    }

    private func killRemainingProcessGroup() async throws(ProcessError) {
        let group = processIdentifier.value
        try await ProcessExit.awaitGroup(group) { () throws(ProcessError) in
            do throws(SubprocessError) { try send(signal: .kill, toProcessGroup: true) } catch {
                switch error.underlyingError {
                case .noSuchProcess: return
                case .notPermitted:
                    let members = try ProcessError.catching(ProcessInstance.running(inGroup: group), as: ProcessError.system)
                    try ProcessError.require(members.isEmpty, .subprocess(error))
                default: throw .subprocess(error)
                }
            }
        }
    }
}

// --- [PLATFORM_OPTIONS]

extension PlatformOptions {
    enum Group {
        case own
        case shared
    }

    var group: Group { (processGroupID.map { id in id == 0 } ?? createSession) ? .own : .shared }

    public static func session(shutDownWithin grace: Duration) -> Self {
        var options = Self()
        options.createSession = true
        options.teardownSequence = [.gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: grace)]
        return options
    }

    public func spawning(startSuspended: Bool = false, inheriting descriptors: [FileDescriptor] = [], disclaimResponsibility: Bool = false) -> Self {
        var options = self
        let configured = unsafe preSpawnProcessConfigurator
        unsafe options.preSpawnProcessConfigurator = { attributes, actions in
            try unsafe configured?(&attributes, &actions)
            try unsafe Self.configureSpawn(&attributes, &actions, startSuspended: startSuspended, inheriting: descriptors, disclaimResponsibility: disclaimResponsibility)
        }
        return startSuspended || !descriptors.isEmpty || disclaimResponsibility ? options : self
    }

    static func configureSpawn(
        _ attributes: inout posix_spawnattr_t?, _ actions: inout posix_spawn_file_actions_t?, startSuspended: Bool, inheriting descriptors: [FileDescriptor], disclaimResponsibility: Bool
    ) throws(Errno) {
        enum Attribute {
            case suspend
            case disclaim
        }
        let settings: [(enabled: Bool, attribute: Attribute)] = [(startSuspended, .suspend), (disclaimResponsibility, .disclaim)]
        try settings.filter(\.enabled).forEach { setting throws(Errno) in
            switch setting.attribute {
            case .suspend: try unsafe suspend(&attributes)
            case .disclaim: try unsafe ProcessInstance.disclaimResponsibility(in: &attributes)
            }
        }
        try descriptors.lazy.uniqued().forEach { descriptor throws(Errno) in try checkPOSIX(unsafe posix_spawn_file_actions_addinherit_np(&actions, descriptor.rawValue)) }
    }

    private static func suspend(_ attributes: inout posix_spawnattr_t?) throws(Errno) {
        var flags: Int16 = 0
        try checkPOSIX(unsafe posix_spawnattr_getflags(&attributes, &flags))
        try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, flags | Int16(POSIX_SPAWN_START_SUSPENDED)))
    }
}

// --- [ENVIRONMENT]

extension Environment {
    public static func loginShell(
        within timeout: Duration, shutDownWithin grace: Duration = .zero, outputLimit: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit,
        updating updates: [Key: String?] = [:], clock: some Clock<Duration> = SuspendingClock()
    ) async throws(ProcessError) -> [Key: String] {
        try await ProcessError.withDeadline(in: timeout, clock: clock) { () async throws(ProcessError) in
            try ProcessError.require(
                updates.allSatisfy { key, value in
                    let name = key.rawValue.utf8
                    return !name.isEmpty && !name.contains { $0 == 0 || $0 == UInt8(ascii: "=") } && value?.utf8.contains(0) != true
                }, .system(.invalidArgument))
            let (home, shell, environment) = try session(of: getuid(), updating: updates)
            let marker = UUID().uuidString
            let command = Configuration(
                executable: .path(shell),
                arguments: Arguments(
                    executablePathOverride: shell.lastComponent.map { name in "-" + name.string }, remainingValues: ["-c", #"/usr/bin/printf '%s\000' "# + marker + "; exec /usr/bin/env -0"]),
                environment: environment, workingDirectory: home, platformOptions: .session(shutDownWithin: grace))
            let printed = try await command.output(.data(limit: outputLimit), errorLimit: errorLimit)
            let start = try ProcessError.require(printed.range(of: Data((marker + "\0").utf8))?.upperBound, or: .environmentMissing(shell: shell))
            return variables(printed[start...].split(separator: 0))
        }
    }

    static func variables<Bytes: Collection<UInt8>>(_ records: some Sequence<Bytes>) -> [Key: String] {
        Dictionary(
            records.lazy.compactMap { record -> (Key, String)? in
                record.firstIndex(of: UInt8(ascii: "=")).flatMap { equals in
                    Key(rawValue: String(decoding: record[..<equals], as: UTF8.self)).map { key in (key, String(decoding: record[record.index(after: equals)...], as: UTF8.self)) }
                }
            }, uniquingKeysWith: { first, _ in first })
    }

    fileprivate static func session(of uid: uid_t, updating updates: [Key: String?]) throws(ProcessError) -> (home: FilePath, shell: FilePath, environment: Self) {
        let (user, home, login) = try account(of: uid, capacity: max(sysconf(_SC_GETPW_R_SIZE_MAX), Int(MAXPATHLEN)))
        let shell = FilePath(login.isEmpty ? _PATH_BSHELL : login)
        let environment = Self.custom(["HOME": home, "USER": user, "LOGNAME": user, "SHELL": shell.string, "PATH": _PATH_DEFPATH])
        return (FilePath(home), shell, environment.updating(updates))
    }

    private static func account(of uid: uid_t, capacity: Int) throws(ProcessError) -> (user: String, home: String, shell: String) {
        do throws(ProcessError) {
            return try withUnsafeTemporaryAllocation(of: CChar.self, capacity: capacity) {
                (buffer: UnsafeMutableBufferPointer<CChar>) throws(ProcessError) -> (user: String, home: String, shell: String) in
                var record = unsafe passwd()
                var found: UnsafeMutablePointer<passwd>?
                let status = unsafe getpwuid_r(uid, &record, buffer.baseAddress, buffer.count, &found)
                return switch (status, unsafe found) {
                case (0, .some): unsafe (String(cString: record.pw_name), String(cString: record.pw_dir), String(cString: record.pw_shell))
                case (0, nil): throw .userMissing(uid)
                case (let status, _): throw .system(Errno(rawValue: status))
                }
            }
        } catch .system(.outOfRange) where capacity <= Int.max / 2 { return try account(of: uid, capacity: capacity * 2) }
    }
}

// --- [SHELL] ---------------------------------------------------------------------------

public actor Shell {
    private var active: Task<Result<Void, ProcessError>, Never>?

    public init() {}

    public func run(
        _ command: String, updating environment: [Environment.Key: String?] = [:], inheriting descriptors: [FileDescriptor] = [], shutDownWithin grace: Duration = .zero
    ) async throws(ProcessError) {
        try ProcessError.checkCancellation()
        let uid = geteuid()
        let (home, _, variables) = try Environment.session(of: uid, updating: ["UID": String(uid)])
        let session = Configuration(
            executable: .path(FilePath(_PATH_BSHELL)), arguments: ["-c", command], environment: variables.updating(environment), workingDirectory: home,
            platformOptions: .session(shutDownWithin: grace).spawning(inheriting: descriptors))
        let previous = active
        previous?.cancel()
        let next = Task {
            _ = await previous?.value
            return await Result { () async throws(ProcessError) in
                try ProcessError.checkCancellation()
                try await session.output(.discarded)
            }
        }
        active = next
        let result = await withTaskCancellationHandler {
            await next.value
        } onCancel: {
            next.cancel()
        }
        try result.get()
    }
}
