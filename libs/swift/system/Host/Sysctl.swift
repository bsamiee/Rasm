import Darwin
import System

// --- [OPERATIONS] ----------------------------------------------------------------------

enum Sysctl {
    static func value<Value: BitwiseCopyable>(_ name: String, _ empty: Value) throws(HostFailure) -> Value {
        try unsafe readValue(subject: name, empty) { buffer, size in unsafe sysctlbyname(name, buffer, &size, nil, 0) }
    }

    static func value<Value: BitwiseCopyable>(_ mib: [Int32], _ empty: Value) throws(HostFailure) -> Value {
        var key: [Int32] = mib
        let subject: String = mib.map(\.description).joined(separator: ".")
        return try unsafe readValue(subject: subject, empty) { buffer, size in unsafe sysctl(&key, u_int(key.count), buffer, &size, nil, 0) }
    }

    static func string(_ name: String) throws(HostFailure) -> String {
        try unsafe readString(subject: name) { buffer, size in unsafe sysctlbyname(name, buffer, &size, nil, 0) }
    }

    static func string(_ mib: [Int32]) throws(HostFailure) -> String {
        var key: [Int32] = mib
        let subject: String = mib.map(\.description).joined(separator: ".")
        return try unsafe readString(subject: subject) { buffer, size in unsafe sysctl(&key, u_int(key.count), buffer, &size, nil, 0) }
    }

    private static func readValue<Value: BitwiseCopyable>(
        subject: String,
        _ empty: Value,
        _ query: (UnsafeMutableRawPointer?, inout Int) -> Int32,
    ) throws(HostFailure) -> Value {
        var value: Value = empty
        var size: Int = MemoryLayout<Value>.size
        let status: Int32 = withUnsafeMutableBytes(of: &value) { buffer in unsafe query(buffer.baseAddress, &size) }
        guard status == 0 else { throw HostFailure(subject: subject, reason: .system(Errno(rawValue: errno))) }
        guard size == MemoryLayout<Value>.size else { throw HostFailure(subject: subject, reason: .size(expected: MemoryLayout<Value>.size, read: size)) }
        return value
    }

    private static func readString(
        subject: String,
        _ query: (UnsafeMutableRawPointer?, inout Int) -> Int32,
    ) throws(HostFailure) -> String {
        var size: Int = 0
        guard query(nil, &size) == 0 else { throw HostFailure(subject: subject, reason: .system(Errno(rawValue: errno))) }
        var text: [UInt8] = Array(repeating: 0, count: size)
        let status: Int32 = text.withUnsafeMutableBytes { buffer in unsafe query(buffer.baseAddress, &size) }
        guard status == 0 else { throw HostFailure(subject: subject, reason: .system(Errno(rawValue: errno))) }
        return String(decoding: text.prefix(size).prefix { unit in unit != 0 }, as: UTF8.self)
    }
}
