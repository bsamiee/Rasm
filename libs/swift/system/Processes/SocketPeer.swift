public import Darwin
internal import Encoding
internal import Files
public import Foundation
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct SocketPeer: Hashable, Sendable {
    public let token: audit_token_t
    public let uuid: UUID
    public let effectiveProcess: ProcessInstance
    public let effectiveUUID: UUID
}

extension SocketPeer {
    public init(of socket: FileDescriptor) throws(Errno) {
        self = try withExtendedLifetime(socket.duplicate(minimum: 0)) { held throws(Errno) in
            let descriptor = held.descriptor
            let token = try audit_token_t(peerOf: descriptor)
            let effectivePID: pid_t = try descriptor.localOption(LOCAL_PEEREPID)
            let effectiveProcess = try effectivePID == token.pid ? ProcessInstance(token) : ProcessInstance(of: effectivePID)
            let peer = try Self(
                token: token, uuid: UUID(uuid: descriptor.localOption(LOCAL_PEERUUID)), effectiveProcess: effectiveProcess, effectiveUUID: UUID(uuid: descriptor.localOption(LOCAL_PEEREUUID)))
            let confirmed: pid_t = try descriptor.localOption(LOCAL_PEEREPID)
            try Errno.require(audit_token_t(peerOf: descriptor) == token && confirmed == effectivePID, .resourceTemporarilyUnavailable)
            _ = try effectiveProcess.requireRunning()
            return peer
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FileDescriptor {
    func localOption<Value: BitwiseCopyable>(_ name: Int32) throws(Errno) -> Value {
        try unsafe readKernel { buffer throws(Errno) in
            var size = socklen_t()
            _ = try fileCall(retryingInterrupts: true) {
                size = socklen_t(buffer.count)
                return unsafe getsockopt(rawValue, SOL_LOCAL, name, buffer.baseAddress, &size)
            }
            try Errno.require(Int(size) == buffer.count, .ioError)
        }
    }
}

extension FilePath {
    public func sendDatagram(_ data: Data) throws(Errno) {
        let socket = OwnedFileDescriptor(FileDescriptor(rawValue: try fileCall { Darwin.socket(AF_UNIX, SOCK_DGRAM, 0) }))
        defer { extendLifetime(socket) }
        try unsafe withSocketAddress { address, size throws(Errno) in
            _ = try fileCall(retryingInterrupts: true) {
                unsafe data.withUnsafeBytes { bytes in unsafe sendto(socket.descriptor.rawValue, bytes.baseAddress, bytes.count, MSG_DONTWAIT, address, size) }
            }
        }
    }

    func withSocketAddress(_ operation: (UnsafePointer<sockaddr>, socklen_t) throws(Errno) -> Void) throws(Errno) {
        var address = sockaddr_un()
        let size = MemoryLayout.size(ofValue: address)
        address.sun_len = UInt8(size)
        address.sun_family = sa_family_t(AF_UNIX)
        try Errno.require(length < MemoryLayout.size(ofValue: address.sun_path), .fileNameTooLong)
        unsafe withPlatformString { path in withUnsafeMutableBytes(of: &address.sun_path) { bytes in unsafe bytes.copyMemory(from: UnsafeRawBufferPointer(start: path, count: length + 1)) } }
        try withUnsafePointer(to: &address) { address throws(Errno) in
            try unsafe address.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer throws(Errno) in try unsafe operation(pointer, socklen_t(size)) }
        }
    }
}
