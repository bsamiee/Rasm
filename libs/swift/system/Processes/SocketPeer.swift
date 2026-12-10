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
            auditToken: Self.option(LOCAL_PEERTOKEN, of: socket, audit_token_t()),
            effectivePID: Self.option(LOCAL_PEEREPID, of: socket, pid_t.zero),
            effectiveUUID: UUID(uuid: Self.option(LOCAL_PEEREUUID, of: socket, UUID_NULL)),
        )
    }

    private static func option<Value: BitwiseCopyable>(_ name: Int32, of socket: FileDescriptor, _ empty: Value) throws(Errno) -> Value {
        var value = empty
        var size = socklen_t(MemoryLayout<Value>.size)
        guard unsafe getsockopt(socket.rawValue, SOL_LOCAL, name, &value, &size) == 0 else { throw Errno(rawValue: errno) }
        return value
    }
}
