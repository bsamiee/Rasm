internal import Concurrency
public import Encoding
public import Foundation
public import Subprocess

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Configuration {
    public static let outputByteLimit = 1 << 20

    // --- [OUTPUT]

    public func text(within timeout: Duration? = nil, limit: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit) async throws(ProcessError) -> String {
        try await run(input: .none, output: .string(limit: max(0, limit)), error: .string(limit: max(0, errorLimit)), within: timeout) { _ in }.standardOutput
    }

    public func lines<Value: Sendable>(
        maxLineBytes: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit, errors receive: @Sendable (String) -> Void = { _ in },
        _ body: (any AsyncSequence<String, CodingError>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> Value {
        let result = try await run(input: .none, output: .sequence, error: .string(limit: max(0, errorLimit)), accepting: { _ in true }) { execution async throws(ProcessError) in
            try await body(JSONLines.chunks(execution.standardOutput.map(Data.init(buffer:)), maxBytes: maxLineBytes).map { line in String(decoding: line, as: UTF8.self) })
        }
        result.standardError.unicodeScalars.split(separator: "\n").forEach { line in receive(String(line)) }
        return try Self.accepted(status: result.terminationStatus, standardError: result.standardError, value: result.closureResult, executable: executable, accepting: nil)
    }

    public func values<Item: Decodable & Sendable, Value: Sendable>(
        _ type: Item.Type, maxLineBytes: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit, using decoder: JSONDecoder = JSONDecoder(dateDecodingStrategy: .iso8601),
        _ body: (any AsyncSequence<Item, any Error>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> Value {
        try await run(input: .none, output: .sequence, error: .string(limit: max(0, errorLimit))) { execution async throws(ProcessError) in
            try await body(JSONLines.chunks(execution.standardOutput.map(Data.init(buffer:)), maxBytes: maxLineBytes).map { line in try JSONLines.decode(type, from: line, using: decoder) })
        }.closureResult
    }

    // --- [EXECUTION]

    @discardableResult public func launch() async throws(ProcessError) -> ProcessIdentifier {
        try ProcessError.checkCancellation()
        let started = Deferred<Result<ProcessIdentifier, ProcessError>>()
        let monitor = Task {
            let ran = await Result { () async throws(ProcessError) in
                try await ProcessError.catching {
                    _ = try await Subprocess.run(self, input: .none, output: .discarded, error: .discarded) { process in started.resolve(.success(process.processIdentifier)) }
                }
            }
            switch ran {
            case .success: break
            case .failure(let error): started.resolve(.failure(error))
            }
        }
        return try await withTaskCancellationHandler { () async throws(ProcessError) in
            try await ProcessError.catching(as: { _ in .cancelled }) { () async throws(CancellationError) in try await started.wait() }.get()
        } onCancel: {
            monitor.cancel()
        }
    }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, accepting accepts: ((TerminationStatus) -> Bool)? = nil, renderStandardError: ((ErrorOutput.OutputType) -> String)? = nil,
        body: (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> ExecutionResult<Value, Output, ErrorOutput> {
        try await Self.execute(executable: executable, accepting: accepts) { () async throws(ProcessError) in
            try await ProcessError.catching { try await Subprocess.run(self, input: input, output: output, error: error, body: body) }.outcome(rendering: renderStandardError)
        }
    }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, within timeout: Duration?, clock: some Clock<Duration> & Sendable = ContinuousClock(),
        accepting accepts: (@Sendable (TerminationStatus) -> Bool)? = nil, renderStandardError: (@Sendable (ErrorOutput.OutputType) -> String)? = nil,
        body: @escaping @Sendable (Execution<Input, Output, ErrorOutput>) async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> ExecutionResult<Value, Output, ErrorOutput> {
        try await Self.execute(executable: executable, within: timeout, clock: clock, accepting: accepts) { () async throws(ProcessError) in
            try await ProcessError.catching { try await Subprocess.run(self, input: input, output: output, error: error, body: body) }.outcome(rendering: renderStandardError)
        }
    }

    package static func execute<Value>(
        executable: Executable, accepting accepts: ((TerminationStatus) -> Bool)? = nil,
        _ spawn: () async throws(ProcessError) -> (status: TerminationStatus, standardError: String, value: Value)
    ) async throws(ProcessError) -> Value {
        try ProcessError.checkCancellation()
        let outcome = await Result(catching: spawn)
        try ProcessError.checkCancellation()
        let (status, standardError, value) = try outcome.get()
        return try Self.accepted(status: status, standardError: standardError, value: value, executable: executable, accepting: accepts)
    }

    package static func execute<Value: Sendable>(
        executable: Executable, within timeout: Duration?, clock: some Clock<Duration> & Sendable = ContinuousClock(), accepting accepts: (@Sendable (TerminationStatus) -> Bool)? = nil,
        _ spawn: @escaping @Sendable () async throws(ProcessError) -> (status: TerminationStatus, standardError: String, value: Value)
    ) async throws(ProcessError) -> Value {
        try ProcessError.checkCancellation()
        switch timeout {
        case nil: return try await execute(executable: executable, accepting: accepts, spawn)
        case let timeout? where timeout <= .zero: throw .init(.timedOut(timeout))
        case let timeout?:
            let outcome = await Result { () async throws(ProcessError) in
                try await Task.withTimeout(timeout, expired: ProcessError(.timedOut(timeout)), clock: clock) { () async throws(ProcessError) in
                    try await execute(executable: executable, accepting: accepts, spawn)
                }
            }
            try ProcessError.checkCancellation()
            return try outcome.get()
        }
    }

    private static func accepted<Value>(
        status: TerminationStatus, standardError: String, value: Value, executable: Executable, accepting accepts: ((TerminationStatus) -> Bool)?
    ) throws(ProcessError) -> Value {
        switch accepts {
        case let accepts? where accepts(status): value
        case nil where status.isSuccess: value
        default: throw .init(.exit(executable, status, standardError: standardError))
        }
    }
}

extension ExecutionResult {
    fileprivate func outcome(rendering render: ((Error.OutputType) -> String)?) -> (status: TerminationStatus, standardError: String, value: Self) {
        let diagnostics: String =
            switch render {
            case let render?: render(standardError)
            case nil:
                switch standardError {
                case let text as String: text
                case let data as Data: String(decoding: data, as: UTF8.self)
                case let bytes as [UInt8]: String(decoding: bytes, as: UTF8.self)
                default: ""
                }
            }
        return (terminationStatus, diagnostics, self)
    }
}
