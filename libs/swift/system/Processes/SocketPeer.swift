public import Darwin
public import Foundation
public import System

// --- [MODELS] --------------------------------------------------------------------------

public struct SocketPeer: Sendable {
    public let auditToken: audit_token_t
    public let effectivePID: pid_t
    public let effectiveUUID: UUID

    public var effectiveUID: uid_t { audit_token_to_euid(auditToken) }
}

extension SocketPeer {
    public init(of socket: FileDescriptor) throws(Errno) {
        try self.init(
            auditToken: Self.option(LOCAL_PEERTOKEN, of: socket), effectivePID: Self.option(LOCAL_PEEREPID, of: socket),
            effectiveUUID: UUID(uuid: Self.option(LOCAL_PEEREUUID, of: socket, as: uuid_t.self)))
    }

    private static func option<Value: BitwiseCopyable>(_ name: Int32, of socket: FileDescriptor, as _: Value.Type = Value.self) throws(Errno) -> Value {
        try unsafe readKernel { buffer throws(Errno) in
            var size = socklen_t(buffer.count)
            let result = unsafe getsockopt(socket.rawValue, SOL_LOCAL, name, buffer.baseAddress, &size)
            switch (result, size) {
            case (0, socklen_t(buffer.count)): break
            case (0, _): throw .ioError
            default: throw Errno(rawValue: errno)
            }
        }
    }
}
