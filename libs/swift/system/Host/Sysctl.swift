internal import Darwin
internal import Encoding
internal import Processes
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

enum Sysctl {
    static func value<Value: BitwiseCopyable>(_ name: String, as _: Value.Type = Value.self) throws(HostError) -> Value {
        try unsafe readValue(.sysctl(name), as: Value.self) { buffer, size in unsafe sysctlbyname(name, buffer, &size, nil, 0) }
    }

    static func value<Value: BitwiseCopyable>(_ mib: [Int32], as _: Value.Type = Value.self) throws(HostError) -> Value {
        var key: [Int32] = mib
        return try unsafe readValue(.mib(mib), as: Value.self) { buffer, size in unsafe sysctl(&key, u_int(key.count), buffer, &size, nil, 0) }
    }

    static func string(_ name: String) throws(HostError) -> String { try unsafe readString(.sysctl(name)) { buffer, size in unsafe sysctlbyname(name, buffer, &size, nil, 0) } }

    static func string(_ mib: [Int32]) throws(HostError) -> String {
        var key: [Int32] = mib
        return try unsafe readString(.mib(mib)) { buffer, size in unsafe sysctl(&key, u_int(key.count), buffer, &size, nil, 0) }
    }

    private static func readValue<Value: BitwiseCopyable>(_ query: HostQuery, as _: Value.Type, _ read: (UnsafeMutableRawPointer?, inout Int) -> Int32) throws(HostError) -> Value {
        try unsafe readKernel { buffer throws(HostError) in
            var size: Int = buffer.count
            let status: Int32 = unsafe read(buffer.baseAddress, &size)
            let outcome: Result<Void, HostError> =
                switch (status, size) {
                case (0, buffer.count): .success(())
                case (0, _): .failure(HostError(.size(query, expected: buffer.count, read: size)))
                default: .failure(HostError(.system(query, Errno(rawValue: errno))))
                }
            try outcome.get()
        }
    }

    private static func readString(_ query: HostQuery, _ read: (UnsafeMutableRawPointer?, inout Int) -> Int32) throws(HostError) -> String {
        func size() throws(HostError) -> Int {
            var bytes = 0
            switch read(nil, &bytes) {
            case 0: return bytes
            default: throw .init(.system(query, Errno(rawValue: errno)))
            }
        }

        func fill(capacity: Int) throws(HostError) -> String {
            var text = [UInt8](repeating: 0, count: max(1, capacity))
            var bytes = text.count
            let status = text.withUnsafeMutableBytes { buffer in unsafe read(buffer.baseAddress, &bytes) }
            switch (status, Errno(rawValue: errno)) {
            case (0, _) where bytes <= text.count: return String(decoding: text.prefix(bytes).prefix { unit in unit != 0 }, as: UTF8.self)
            case (0, _): throw .init(.size(query, expected: text.count, read: bytes))
            case (_, .noMemory):
                let required = bytes > text.count ? bytes : try size()
                switch required {
                case _ where required > text.count: return try fill(capacity: required)
                default: throw .init(.system(query, .noMemory))
                }
            case (_, let failure): throw .init(.system(query, failure))
            }
        }
        return try fill(capacity: size())
    }
}
