internal import Concurrency
public import Encoding
public import Foundation
public import Subprocess

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Configuration {
    public static let outputByteLimit = 1 << 20

    private var subject: String { executable.description }

    // --- [OUTPUT]

    public func text(within timeout: Duration? = nil, limit: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit) async throws(DomainError<ProcessReason>) -> String {
        try await run(input: .none, output: .string(limit: max(0, limit)), error: .string(limit: max(0, errorLimit)), within: timeout) { _ in }.standardOutput
    }

    public func lines<Value: Sendable>(
        maxLineBytes: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit, errors receive: @Sendable (String) -> Void = { _ in },
        _ body: (any AsyncSequence<String, any Error>) async throws -> Value
    ) async throws(DomainError<ProcessReason>) -> Value {
        let result = try await run(input: .none, output: .sequence, error: .string(limit: max(0, errorLimit)), accepting: { _ in true }) { execution in
            try await body(JSONLines.chunks(execution.standardOutput.map(Data.init(buffer:)), maxBytes: maxLineBytes).map { line in String(decoding: line, as: UTF8.self) })
        }
        result.standardError.unicodeScalars.split(separator: "\n").forEach { line in receive(String(line)) }
        return try Self.accepted(status: result.terminationStatus, standardError: result.standardError, value: result.closureResult, subject: subject, accepting: nil)
    }

    public func values<Item: Decodable & Sendable, Value: Sendable>(
        _ type: Item.Type, maxLineBytes: Int = Configuration.outputByteLimit, errorLimit: Int = Configuration.outputByteLimit, using decoder: JSONDecoder = JSONDecoder(dateDecodingStrategy: .iso8601),
        _ body: (any AsyncSequence<Item, any Error>) async throws -> Value
    ) async throws(DomainError<ProcessReason>) -> Value {
        try await run(input: .none, output: .sequence, error: .string(limit: max(0, errorLimit))) { execution in
            try await body(JSONLines.chunks(execution.standardOutput.map(Data.init(buffer:)), maxBytes: maxLineBytes).map { line in try JSONLines.decode(type, from: line, using: decoder) })
        }.closureResult
    }

    // --- [EXECUTION]

    @discardableResult public func launch() async throws(DomainError<ProcessReason>) -> ProcessIdentifier {
        let started = Deferred<Result<ProcessIdentifier, any Error>>()
        return try await DomainError<ProcessReason>.catching(subject: subject) {
            try Task.checkCancellation()
            let monitor = Task {
                do {
                    _ = try await Subprocess.run(self, input: .none, output: .discarded, error: .discarded) { process in
                        started.resolve(.success(process.processIdentifier))
                    }
                } catch { started.resolve(.failure(error)) }
            }
            return try await withTaskCancellationHandler { try await started.wait().get() } onCancel: { monitor.cancel() }
        }
    }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, subject: String? = nil, accepting accepts: ((TerminationStatus) -> Bool)? = nil,
        renderStandardError: ((ErrorOutput.OutputType) -> String)? = nil, body: (Execution<Input, Output, ErrorOutput>) async throws -> Value
    ) async throws(DomainError<ProcessReason>) -> ExecutionResult<Value, Output, ErrorOutput> {
        try await Self.execute(subject: subject ?? self.subject, accepting: accepts) {
            try await Subprocess.run(self, input: input, output: output, error: error, body: body).outcome(rendering: renderStandardError)
        }
    }

    @discardableResult public func run<Input: InputProtocol, Output: OutputProtocol, ErrorOutput: ErrorOutputProtocol, Value: Sendable>(
        input: Input, output: Output, error: ErrorOutput, within timeout: Duration?, subject: String? = nil, clock: some Clock<Duration> & Sendable = ContinuousClock(),
        accepting accepts: (@Sendable (TerminationStatus) -> Bool)? = nil, renderStandardError: (@Sendable (ErrorOutput.OutputType) -> String)? = nil,
        body: @escaping @Sendable (Execution<Input, Output, ErrorOutput>) async throws -> Value
    ) async throws(DomainError<ProcessReason>) -> ExecutionResult<Value, Output, ErrorOutput> {
        try await Self.execute(subject: subject ?? self.subject, within: timeout, clock: clock, accepting: accepts) {
            try await Subprocess.run(self, input: input, output: output, error: error, body: body).outcome(rendering: renderStandardError)
        }
    }

    package static func execute<Value>(
        subject: String, accepting accepts: ((TerminationStatus) -> Bool)? = nil, _ spawn: () async throws -> (status: TerminationStatus, standardError: String, value: Value)
    ) async throws(DomainError<ProcessReason>) -> Value {
        try await DomainError<ProcessReason>.catching(subject: subject) {
            try Task.checkCancellation()
            let outcome = await Result(catching: spawn)
            try Task.checkCancellation()
            let (status, standardError, value) = try outcome.get()
            return try Self.accepted(status: status, standardError: standardError, value: value, subject: subject, accepting: accepts)
        }
    }

    package static func execute<Value: Sendable>(
        subject: String, within timeout: Duration?, clock: some Clock<Duration> & Sendable = ContinuousClock(), accepting accepts: (@Sendable (TerminationStatus) -> Bool)? = nil,
        _ spawn: @escaping @Sendable () async throws -> (status: TerminationStatus, standardError: String, value: Value)
    ) async throws(DomainError<ProcessReason>) -> Value {
        switch (Task.isCancelled, timeout) {
        case (true, _): throw .init(subject: subject, reason: .cancelled)
        case (false, nil): return try await execute(subject: subject, accepting: accepts, spawn)
        case (false, let timeout?) where timeout <= .zero: throw .init(subject: subject, reason: .timedOut(timeout))
        case (false, let timeout?):
            do throws(DomainError<ProcessReason>) {
                let result = try await Task.withTimeout(timeout, expired: DomainError<ProcessReason>(subject: subject, reason: .timedOut(timeout)), clock: clock) {
                    () async throws(DomainError<ProcessReason>) in try await execute(subject: subject, accepting: accepts, spawn)
                }
                return switch Task.isCancelled {
                case true: throw .init(subject: subject, reason: .cancelled)
                case false: result
                }
            } catch { throw Task.isCancelled ? .init(subject: subject, reason: .cancelled) : error }
        }
    }

    private static func accepted<Value>(
        status: TerminationStatus, standardError: String, value: Value, subject: String, accepting accepts: ((TerminationStatus) -> Bool)?
    ) throws(DomainError<ProcessReason>) -> Value {
        switch accepts?(status) ?? status.isSuccess {
        case true: value
        case false: throw .init(subject: subject, reason: .exit(status, standardError: standardError))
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
