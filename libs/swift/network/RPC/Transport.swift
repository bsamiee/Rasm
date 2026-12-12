internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
public import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum RPCTransport: Sendable {
    case standardStreams
    case socket(URL)
    case process(Configuration)

    func withPeer<Value: Sendable>(
        allowedUID: uid_t, maxLineBytes: Int, _ body: @escaping @Sendable (RPCPeer) async throws(DomainError<RPCReason>) -> Value
    ) async throws(DomainError<RPCReason>) -> (status: TerminationStatus?, value: Value) {
        switch self {
        case .standardStreams:
            let output = try RPCDescriptor(duplicating: .standardOutput, subject: "standard streams")
            let value = try await output.withPeer(reading: .standardInput, maxLineBytes: maxLineBytes, body)
            return (nil, value)
        case .socket(let url):
            let socket = try await RPCSocket.connect(to: url, allowedUID: allowedUID)
            let value = try await socket.withPeer(reading: socket.descriptor, maxLineBytes: maxLineBytes, body)
            return (nil, value)
        case .process(let configuration):
            do {
                try Task.checkCancellation()
                let invoked = try await Subprocess.run(configuration, input: .inputWriter, output: .sequence, error: .discarded) { execution in
                    let input = execution.standardInputWriter
                    let peer = RPCPeer(lines: JSONLines.chunks(execution.standardOutput.map(Data.init(buffer:)), maxBytes: maxLineBytes), write: { line in _ = try await input.write(line) })
                    return try await body(peer)
                }
                try Task.checkCancellation()
                return (invoked.terminationStatus, invoked.closureResult)
            } catch let failure as DomainError<RPCReason> { throw failure } catch { throw DomainError(subject: configuration.executable.description, cause: error) }
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct RPCPeer: Sendable {
    let lines: any AsyncSequence<Data, any Error> & Sendable
    let write: @Sendable (Data) async throws -> Void
}

final class RPCDescriptor: Sendable {
    private let owned: OwnedFileDescriptor
    private let subject: String

    var descriptor: FileDescriptor { owned.descriptor }

    init(owning descriptor: consuming OwnedFileDescriptor, subject: String) {
        owned = descriptor
        self.subject = subject
    }

    convenience init(duplicating source: FileDescriptor, subject: String) throws(DomainError<RPCReason>) {
        let descriptor = Darwin.fcntl(source.rawValue, F_DUPFD_CLOEXEC, 0)
        let copy: OwnedFileDescriptor = try Self.owned(descriptor, subject: subject)
        self.init(owning: copy, subject: subject)
    }

    static func owned(_ descriptor: Int32, subject: String) throws(DomainError<RPCReason>) -> OwnedFileDescriptor {
        switch descriptor {
        case 0...: OwnedFileDescriptor(FileDescriptor(rawValue: descriptor))
        default: throw DomainError(subject: subject, cause: Errno(rawValue: errno))
        }
    }

    func withPeer<Value: Sendable>(
        reading input: FileDescriptor, maxLineBytes: Int, _ body: @Sendable (RPCPeer) async throws(DomainError<RPCReason>) -> Value
    ) async throws(DomainError<RPCReason>) -> Value {
        let queue = DispatchQueue(label: "RPC \(subject)")
        switch Darwin.fcntl(descriptor.rawValue, F_SETNOSIGPIPE, 1) {
        case -1: throw DomainError(subject: subject, cause: Errno(rawValue: errno))
        default: break
        }
        let released = Deferred<Int32>()
        let output = DispatchIO(type: .stream, fileDescriptor: descriptor.rawValue, queue: queue) { [self] error in withExtendedLifetime(self) { _ = released.resolve(error) } }
        let chunks = input.chunks(queue: queue).map { try $0.get() }
        let result = await Result { () async throws(DomainError<RPCReason>) in
            try await body(RPCPeer(lines: JSONLines.chunks(chunks, maxBytes: maxLineBytes), write: { line in try await output.write(line, on: queue) }))
        }
        output.close(flags: .stop)
        let cleanup = await withTaskCancellationShield { try? await released.wait() }
        let value = try result.get()
        return switch cleanup {
        case let error? where error != 0: throw DomainError(subject: subject, cause: Errno(rawValue: error))
        default: value
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DispatchIO {
    fileprivate func write(_ line: Data, on queue: DispatchQueue) async throws(Errno) {
        let payload = unsafe line.withUnsafeBytes { bytes in unsafe DispatchData(bytes: bytes) }
        try await withTaskCancellationHandler { () async throws(Errno) in
            let result: Result<Void, Errno> = await withCheckedContinuation { continuation in
                write(offset: 0, data: payload, queue: queue) { done, _, error in
                    switch done {
                    case true: continuation.resume(returning: error == 0 ? .success(()) : .failure(Errno(rawValue: error)))
                    case false: break
                    }
                }
            }
            try result.get()
        } onCancel: {
            self.close(flags: .stop)
        }
    }
}
