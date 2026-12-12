internal import Darwin
public import Foundation
public import System

// --- [SERVICES] ------------------------------------------------------------------------

public enum UnixSocket: Sendable {
    public static func connect(to path: FilePath, receiveTimeout: Duration = .zero) throws(Errno) -> FileDescriptor {
        try unsafe open(at: path, receiveTimeout: receiveTimeout) { socket, address, length in unsafe Darwin.connect(socket, address, length) }
    }

    public static func bind(to path: FilePath) throws(Errno) -> FileDescriptor { try unsafe open(at: path) { socket, address, length in unsafe Darwin.bind(socket, address, length) } }

    private static func open(at path: FilePath, receiveTimeout: Duration = .zero, _ attach: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) throws(Errno) -> FileDescriptor {
        var address = sockaddr_un()
        let pathBytes = Array(path.string.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw .fileNameTooLong }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in unsafe target.copyBytes(from: pathBytes) }

        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Errno(rawValue: errno) }
        let (seconds, attoseconds) = receiveTimeout.components
        var timeout = timeval(tv_sec: Int(seconds), tv_usec: Int32(attoseconds / 1_000_000_000_000))
        var ignoresBrokenPipe: Int32 = 1
        let isConfigured =
            unsafe Darwin.setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &ignoresBrokenPipe, socklen_t(MemoryLayout<Int32>.size)) == 0
            && (unsafe Darwin.setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))) == 0
        let isAttached =
            isConfigured
            && withUnsafeBytes(of: address) { bytes in
                unsafe bytes.withMemoryRebound(to: sockaddr.self) { target in
                    unsafe target.baseAddress.map { pointer in unsafe attach(socket, pointer, socklen_t(MemoryLayout<sockaddr_un>.size)) } == 0
                }
            }
        guard isAttached else {
            let error = Errno(rawValue: errno)
            _ = Darwin.close(socket)
            throw error
        }
        return FileDescriptor(rawValue: socket)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FileDescriptor {
    public func readLine() throws -> Data {
        var line = Data()
        var byte: UInt8 = 0
        while try withUnsafeMutableBytes(of: &byte, { target in try unsafe read(into: target) }) == 1, byte != UInt8(ascii: "\n") { line.append(byte) }
        return line
    }
}
