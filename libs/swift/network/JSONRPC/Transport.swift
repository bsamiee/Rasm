internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
public import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum Transport: Sendable {
    case standardStreams
    case socket(URL)
    case process(Configuration)

    func withPeer<Value: Sendable>(
        allowedUser: UserID, maxLineBytes: Int, _ body: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Value
    ) async throws(JSONRPCError) -> (status: TerminationStatus?, value: Value) {
        switch self {
        case .standardStreams:
            let output = try JSONRPCError.catching(as: JSONRPCError.Reason.system) { () throws(Errno) in try Descriptor(duplicating: .standardOutput) }
            return (nil, try await output.withPeer(reading: .standardInput, maxLineBytes: maxLineBytes, body))
        case .socket(let url):
            let socket = try await Socket.connect(to: url, allowedUser: allowedUser)
            return (nil, try await socket.withPeer(reading: socket.descriptor, maxLineBytes: maxLineBytes, body))
        case .process(let configuration):
            let invoked = try await JSONRPCError.catching {
                try Task.checkCancellation()
                let invoked = try await Subprocess.run(configuration, input: .inputWriter, output: .sequence, error: .discarded) { execution in
                    let input = execution.standardInputWriter
                    let lines = JSONLines.chunks(execution.standardOutput.map(Data.init(buffer:)), maxBytes: maxLineBytes)
                    return try await body(Peer(lines: lines, write: { line throws(JSONRPCError) in try await JSONRPCError.catching { _ = try await input.write(line) } }))
                }
                try Task.checkCancellation()
                return invoked
            }
            return (invoked.terminationStatus, invoked.closureResult)
        }
    }
}

struct Peer: Sendable {
    let lines: any AsyncSequence<Data, CodingError> & Sendable
    let write: @Sendable (Data) async throws(JSONRPCError) -> Void
}

final class Descriptor: Sendable {
    private let owned: OwnedFileDescriptor

    init(owning descriptor: consuming OwnedFileDescriptor) { owned = descriptor }

    convenience init(duplicating source: FileDescriptor) throws(Errno) {
        self.init(owning: OwnedFileDescriptor(FileDescriptor(rawValue: try fileCall { Darwin.fcntl(source.rawValue, F_DUPFD_CLOEXEC, 0) })))
    }

    var descriptor: FileDescriptor { owned.descriptor }

    func withPeer<Value: Sendable>(reading input: FileDescriptor, maxLineBytes: Int, _ body: @Sendable (Peer) async throws(JSONRPCError) -> Value) async throws(JSONRPCError) -> Value {
        let queue = DispatchQueue(label: String(reflecting: Self.self))
        _ = try JSONRPCError.catching(as: JSONRPCError.Reason.system) { () throws(Errno) in try fileCall { Darwin.fcntl(descriptor.rawValue, F_SETNOSIGPIPE, 1) } }
        let released = Deferred<Int32>()
        let output = DispatchIO(type: .stream, fileDescriptor: descriptor.rawValue, queue: queue) { [self] error in withExtendedLifetime(self) { _ = released.resolve(error) } }
        return try await AggregateError<JSONRPCError>.withCleanup(
            { () async throws(JSONRPCError) in
                try await body(
                    Peer(
                        lines: JSONLines.chunks(input.chunks(queue: queue), maxBytes: maxLineBytes),
                        write: { line throws(JSONRPCError) in
                            try await JSONRPCError.catching(as: { code in Task.isCancelled ? .cancelled : .system(code) }) { () async throws(Errno) in try await output.write(line, on: queue) }
                        }))
            },
            cleanup: { () async throws(JSONRPCError) in
                output.close(flags: .stop)
                switch await Result(catching: released.wait) {
                case .success(let error) where error != 0: throw JSONRPCError(.system(Errno(rawValue: error)))
                case .success, .failure: ()
                }
            }, combine: JSONRPCError.combined)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DispatchIO {
    fileprivate func write(_ line: Data, on queue: DispatchQueue) async throws(Errno) {
        let payload = unsafe line.withUnsafeBytes { bytes in unsafe DispatchData(bytes: bytes) }
        try await withTaskCancellationHandler { () async throws(Errno) in
            let result: Result<Void, Errno> = await withCheckedContinuation { continuation in
                write(offset: 0, data: payload, queue: queue) { done, _, error in
                    switch done ? (error == 0 ? Result<Void, Errno>.success(()) : .failure(Errno(rawValue: error))) : nil {
                    case let outcome?: continuation.resume(returning: outcome)
                    case nil: ()
                    }
                }
            }
            try result.get()
        } onCancel: {
            self.close(flags: .stop)
        }
    }
}
