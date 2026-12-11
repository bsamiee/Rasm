internal import Darwin
internal import Errors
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

    static func string(_ name: String) throws(DomainError<HostReason>) -> String {
        try unsafe readString(subject: name) { buffer, size in unsafe sysctlbyname(name, buffer, &size, nil, 0) }
    }

    static func string(_ mib: [Int32]) throws(DomainError<HostReason>) -> String {
        var key: [Int32] = mib
        let subject: String = mib.map(\.description).joined(separator: ".")
        return try unsafe readString(subject: subject) { buffer, size in unsafe sysctl(&key, u_int(key.count), buffer, &size, nil, 0) }
    }

    private static func readValue<Value: BitwiseCopyable>(
        subject: String,
        as _: Value.Type,
        _ query: (UnsafeMutableRawPointer?, inout Int) -> Int32,
    ) throws(DomainError<HostReason>) -> Value {
        try withUnsafeTemporaryAllocation(byteCount: MemoryLayout<Value>.size, alignment: MemoryLayout<Value>.alignment) { buffer throws(DomainError<HostReason>) -> Value in
            unsafe buffer.initializeMemory(as: UInt8.self, repeating: 0)
            var size: Int = MemoryLayout<Value>.size
            let status: Int32 = unsafe query(buffer.baseAddress, &size)
            guard status == 0 else { throw DomainError<HostReason>(subject: subject, reason: .system(Errno(rawValue: errno))) }
            guard size == MemoryLayout<Value>.size else { throw DomainError<HostReason>(subject: subject, reason: .size(expected: MemoryLayout<Value>.size, read: size)) }
            return unsafe buffer.load(as: Value.self)
        }
    }

    private static func readString(
        subject: String,
        _ query: (UnsafeMutableRawPointer?, inout Int) -> Int32,
    ) throws(DomainError<HostReason>) -> String {
        while true {
            var size: Int = 0
            guard query(nil, &size) == 0 else { throw DomainError<HostReason>(subject: subject, reason: .system(Errno(rawValue: errno))) }
            var text: [UInt8] = Array(repeating: 0, count: size)
            let status: Int32 = text.withUnsafeMutableBytes { buffer in unsafe query(buffer.baseAddress, &size) }
            if status == 0 {
                return String(decoding: text.prefix(size).prefix { unit in unit != 0 }, as: UTF8.self)
            }
            let failure = Errno(rawValue: errno)
            guard failure == .noMemory else { throw DomainError<HostReason>(subject: subject, reason: .system(failure)) }
        }
    }
}
