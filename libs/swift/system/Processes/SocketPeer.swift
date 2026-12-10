package import Darwin
package import Foundation
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct SocketPeer: Sendable {
    package let auditToken: audit_token_t
    package let effectivePID: pid_t
    package let effectiveUUID: UUID

    package var effectiveUID: uid_t { audit_token_to_euid(auditToken) }
}

extension SocketPeer {
    package init(of socket: FileDescriptor) throws(Errno) {
        try self.init(
            auditToken: Self.option(LOCAL_PEERTOKEN, of: socket),
            effectivePID: Self.option(LOCAL_PEEREPID, of: socket),
            effectiveUUID: UUID(uuid: Self.option(LOCAL_PEEREUUID, of: socket, as: uuid_t.self)),
        )
    }

    private static func option<Value: BitwiseCopyable>(_ name: Int32, of socket: FileDescriptor, as _: Value.Type = Value.self) throws(Errno) -> Value {
        try withUnsafeTemporaryAllocation(byteCount: MemoryLayout<Value>.size, alignment: MemoryLayout<Value>.alignment) { buffer throws(Errno) in
            _ = unsafe buffer.initializeMemory(as: UInt8.self, repeating: 0)
            var size = socklen_t(buffer.count)
            guard unsafe getsockopt(socket.rawValue, SOL_LOCAL, name, buffer.baseAddress, &size) == 0 else { throw Errno(rawValue: errno) }
            guard size == socklen_t(buffer.count) else { throw .ioError }
            return unsafe buffer.load(as: Value.self)
        }
    }
}
