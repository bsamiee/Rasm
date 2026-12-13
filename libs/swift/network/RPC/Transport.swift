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
        allowedUID: uid_t, maxLineBytes: Int, _ body: @escaping @Sendable (RPCPeer) async throws(RPCError) -> Value
    ) async throws(RPCError) -> (status: TerminationStatus?, value: Value) {
        switch self {
        case .standardStreams:
            let output = try RPCError.catching(as: RPCError.Reason.system) { () throws(Errno) in try RPCDescriptor(duplicating: .standardOutput) }
            return (nil, try await output.withPeer(reading: .standardInput, maxLineBytes: maxLineBytes, body))
        case .socket(let url):
            let socket = try await RPCSocket.connect(to: url, allowedUID: allowedUID)
            return (nil, try await socket.withPeer(reading: socket.descriptor, maxLineBytes: maxLineBytes, body))
        case .process(let configuration):
            let invoked = try await RPCError.catching {
                try Task.checkCancellation()
                let invoked = try await Subprocess.run(configuration, input: .inputWriter, output: .sequence, error: .discarded) { execution in
                    let input = execution.standardInputWriter
                    let lines = JSONLines.chunks(execution.standardOutput.map(Data.init(buffer:)), maxBytes: maxLineBytes)
                    return try await body(RPCPeer(lines: lines, write: { line throws(RPCError) in try await RPCError.catching { _ = try await input.write(line) } }))
                }
                try Task.checkCancellation()
                return invoked
            }
            return (invoked.terminationStatus, invoked.closureResult)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct RPCPeer: Sendable {
    let lines: any AsyncSequence<Data, CodingError> & Sendable
    let write: @Sendable (Data) async throws(RPCError) -> Void
}

final class RPCDescriptor: Sendable {
    private let owned: OwnedFileDescriptor

    var descriptor: FileDescriptor { owned.descriptor }

    init(owning descriptor: consuming OwnedFileDescriptor) { owned = descriptor }

    convenience init(duplicating source: FileDescriptor) throws(Errno) { self.init(owning: try Self.owned(Darwin.fcntl(source.rawValue, F_DUPFD_CLOEXEC, 0))) }

    static func owned(_ descriptor: Int32) throws(Errno) -> OwnedFileDescriptor {
        switch descriptor {
        case 0...: OwnedFileDescriptor(FileDescriptor(rawValue: descriptor))
        default: throw Errno(rawValue: errno)
        }
    }

    func withPeer<Value: Sendable>(reading input: FileDescriptor, maxLineBytes: Int, _ body: @Sendable (RPCPeer) async throws(RPCError) -> Value) async throws(RPCError) -> Value {
        let queue = DispatchQueue(label: String(reflecting: Self.self))
        switch Darwin.fcntl(descriptor.rawValue, F_SETNOSIGPIPE, 1) {
        case -1: throw RPCError(.system(Errno(rawValue: errno)))
        default: break
        }
        let released = Deferred<Int32>()
        let output = DispatchIO(type: .stream, fileDescriptor: descriptor.rawValue, queue: queue) { [self] error in withExtendedLifetime(self) { _ = released.resolve(error) } }
        let chunks = input.chunks(queue: queue).map { try $0.get() }
        let result = await Result { () async throws(RPCError) in
            try await body(
                RPCPeer(
                    lines: JSONLines.chunks(chunks, maxBytes: maxLineBytes),
                    write: { line throws(RPCError) in try await RPCError.catching(as: RPCError.Reason.system) { () async throws(Errno) in try await output.write(line, on: queue) } }))
        }
        output.close(flags: .stop)
        let cleanup = await withTaskCancellationShield { await Result(catching: released.wait) }
        let value = try result.get()
        return switch cleanup {
        case .success(let error) where error != 0: throw RPCError(.system(Errno(rawValue: error)))
        case .success, .failure: value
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
                    let completion: Result<Void, Errno>? = done ? (error == 0 ? .success(()) : .failure(Errno(rawValue: error))) : nil
                    _ = completion.map { outcome in continuation.resume(returning: outcome) }
                }
            }
            try result.get()
        } onCancel: {
            self.close(flags: .stop)
        }
    }
}
