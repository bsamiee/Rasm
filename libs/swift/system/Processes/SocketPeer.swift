public import Darwin
internal import Encoding
internal import Files
public import Foundation
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct SocketPeer: Sendable {
    public let auditToken: audit_token_t
    public let uuid: UUID
    public let effectivePID: pid_t
    public let effectiveUUID: UUID

    public var pid: pid_t { audit_token_to_pid(auditToken) }
    public var pidVersion: Int32 { audit_token_to_pidversion(auditToken) }
    public var auditSessionID: au_asid_t { audit_token_to_asid(auditToken) }
    public var auditUID: uid_t { audit_token_to_auid(auditToken) }
    public var effectiveUID: uid_t { audit_token_to_euid(auditToken) }
    public var effectiveGID: gid_t { audit_token_to_egid(auditToken) }
    public var realUID: uid_t { audit_token_to_ruid(auditToken) }
    public var realGID: gid_t { audit_token_to_rgid(auditToken) }
}

extension SocketPeer {
    public init(of socket: FileDescriptor) throws(Errno) {
        self = try withExtendedLifetime(socket.duplicate(minimum: 0)) { held throws(Errno) in
            let descriptor = held.descriptor.rawValue
            func option<Value: BitwiseCopyable>(_ name: Int32) throws(Errno) -> Value {
                try unsafe readKernel { buffer throws(Errno) in
                    var size = socklen_t()
                    _ = try fileCall(retryingInterrupts: true) {
                        size = socklen_t(buffer.count)
                        return unsafe getsockopt(descriptor, SOL_LOCAL, name, buffer.baseAddress, &size)
                    }
                    try Errno.require(Int(size) == buffer.count, .ioError)
                }
            }
            let peer = try Self(auditToken: option(LOCAL_PEERTOKEN), uuid: UUID(uuid: option(LOCAL_PEERUUID)), effectivePID: option(LOCAL_PEEREPID), effectiveUUID: UUID(uuid: option(LOCAL_PEEREUUID)))
            let last: audit_token_t = try option(LOCAL_PEERTOKEN)
            try Errno.require(peer.pid == audit_token_to_pid(last) && peer.pidVersion == audit_token_to_pidversion(last), .resourceTemporarilyUnavailable)
            return peer
        }
    }
}
