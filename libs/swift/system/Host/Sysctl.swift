internal import Darwin
internal import Encoding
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
            switch (status, size) {
            case (0, buffer.count): break
            case (0, _): throw DomainError<HostReason>(subject: subject, reason: .size(expected: buffer.count, read: size))
            default: throw DomainError<HostReason>(subject: subject, reason: .system(Errno(rawValue: errno)))
            }
        }
    }

    private static func readString(subject: String, _ query: (UnsafeMutableRawPointer?, inout Int) -> Int32) throws(DomainError<HostReason>) -> String {
        func size() throws(DomainError<HostReason>) -> Int {
            var bytes = 0
            switch query(nil, &bytes) {
            case 0: return bytes
            default: throw .init(subject: subject, reason: .system(Errno(rawValue: errno)))
            }
        }

        func read(capacity: Int) throws(DomainError<HostReason>) -> String {
            var text = [UInt8](repeating: 0, count: max(1, capacity))
            var bytes = text.count
            let status = text.withUnsafeMutableBytes { buffer in unsafe query(buffer.baseAddress, &bytes) }
            switch (status, Errno(rawValue: errno)) {
            case (0, _) where bytes <= text.count: return String(decoding: text.prefix(bytes).prefix { unit in unit != 0 }, as: UTF8.self)
            case (0, _): throw .init(subject: subject, reason: .size(expected: text.count, read: bytes))
            case (_, .noMemory):
                let required = bytes > text.count ? bytes : try size()
                switch required {
                case _ where required > text.count: return try read(capacity: required)
                default: throw .init(subject: subject, reason: .system(.noMemory))
                }
            case (_, let failure): throw .init(subject: subject, reason: .system(failure))
            }
        }
        return try read(capacity: size())
    }
}
