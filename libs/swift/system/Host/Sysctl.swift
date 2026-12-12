internal import Darwin
internal import Errors
internal import Processes
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

enum Sysctl {
    static func value<Value: BitwiseCopyable>(_ name: String, as _: Value.Type = Value.self) throws(DomainError<HostReason>) -> Value {
        try unsafe readValue(subject: name, as: Value.self) { buffer, size in unsafe sysctlbyname(name, buffer, &size, nil, 0) }
    }

    static func value<Value: BitwiseCopyable>(_ mib: [Int32], as _: Value.Type = Value.self) throws(DomainError<HostReason>) -> Value {
        var key: [Int32] = mib
        let subject: String = mib.map(\.description).joined(separator: ".")
        return try unsafe readValue(subject: subject, as: Value.self) { buffer, size in unsafe sysctl(&key, u_int(key.count), buffer, &size, nil, 0) }
    }

    static func string(_ name: String) throws(DomainError<HostReason>) -> String { try unsafe readString(subject: name) { buffer, size in unsafe sysctlbyname(name, buffer, &size, nil, 0) } }

    static func string(_ mib: [Int32]) throws(DomainError<HostReason>) -> String {
        var key: [Int32] = mib
        let subject: String = mib.map(\.description).joined(separator: ".")
        return try unsafe readString(subject: subject) { buffer, size in unsafe sysctl(&key, u_int(key.count), buffer, &size, nil, 0) }
    }

    private static func readValue<Value: BitwiseCopyable>(subject: String, as _: Value.Type, _ query: (UnsafeMutableRawPointer?, inout Int) -> Int32) throws(DomainError<HostReason>) -> Value {
        try unsafe readKernel { buffer throws(DomainError<HostReason>) in
            var size: Int = buffer.count
            let status: Int32 = unsafe query(buffer.baseAddress, &size)
            guard status == 0 else { throw DomainError<HostReason>(subject: subject, reason: .system(Errno(rawValue: errno))) }
            guard size == buffer.count else { throw DomainError<HostReason>(subject: subject, reason: .size(expected: buffer.count, read: size)) }
        }
    }

    private static func readString(subject: String, _ query: (UnsafeMutableRawPointer?, inout Int) -> Int32) throws(DomainError<HostReason>) -> String {
        var size: Int = 0
        guard query(nil, &size) == 0 else { throw DomainError<HostReason>(subject: subject, reason: .system(Errno(rawValue: errno))) }
        var text: [UInt8] = Array(repeating: 0, count: size)
        let status: Int32 = text.withUnsafeMutableBytes { buffer in unsafe query(buffer.baseAddress, &size) }
        return switch (status, Errno(rawValue: errno)) {
        case (0, _): String(decoding: text.prefix(size).prefix { unit in unit != 0 }, as: UTF8.self)
        case (_, .noMemory): try unsafe readString(subject: subject, query)
        case (_, let failure): throw DomainError<HostReason>(subject: subject, reason: .system(failure))
        }
    }
}
