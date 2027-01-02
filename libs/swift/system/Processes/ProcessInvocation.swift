internal import Algorithms
internal import Darwin
internal import Encoding
internal import Files
public import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Dictionary where Key == Environment.Key, Value == String {
    public func excluding(prefixes: [String]) -> Self { prefixes.isEmpty ? self : filter { key, _ in !prefixes.contains(where: key.rawValue.hasPrefix) } }
}

extension ProcessInstance {
    public struct Invocation: Equatable, Sendable {
        public let arguments: [String]
        public let environment: [Environment.Key: String]?
    }

    public func invocation() throws(Errno) -> Invocation {
        try read { () throws(Errno) in
            let name = [CTL_KERN, KERN_PROCARGS2, pid]
            let maximum = try fileCall { sysconf(_SC_ARG_MAX) }
            try Errno.require(maximum <= Int(Int32.max) - MemoryLayout<Int32>.size, .overflow)
            let limit = maximum + MemoryLayout<Int32>.size
            let estimate = Int(try controlBytes(name, into: nil, size: 0))
            let capacity = min(estimate + 1, limit)
            func load(_ size: Int) throws(Errno) -> [UInt8] {
                try unsafe [UInt8](unsafeUninitializedCapacity: size) { buffer, count throws(Errno) in
                    let written = Int(try unsafe controlBytes(name, into: buffer.baseAddress, size: Int32(size)))
                    try Errno.require((0...size).contains(written), .overflow)
                    count = written
                }
            }
            let first = Result { () throws(Errno) in try load(capacity) }
            let retry = capacity < limit && (first.failure == .noMemory || first.success?.count == capacity)
            return try Self.parseInvocation(from: retry ? load(limit) : first.get())
        }
    }

    static func parseInvocation(from area: [UInt8]) throws(Errno) -> Invocation {
        let header = MemoryLayout<Int32>.size
        let alignment = MemoryLayout<user_addr_t>.size
        try Errno.require(area.count > header && area.last == 0, .invalidArgument)
        let argumentCount = Int(area.span.bytes.load(fromByteOffset: 0, as: Int32.self))
        let payload = area.dropFirst(header)
        let end = try Errno.require(payload.firstIndex(of: 0), or: .invalidArgument)
        let path = payload[..<end]
        try Errno.require(argumentCount >= 0 && !path.isEmpty, .invalidArgument)
        switch argumentCount {
        case 1 where payload[end...].dropLast().elementsEqual(chain([0, 0], path)): return Invocation(arguments: [String(decoding: path, as: UTF8.self)], environment: nil)
        default:
            let start = end + alignment - path.count % alignment
            try Errno.require(start <= payload.endIndex && payload[end..<start].allSatisfy { $0 == 0 }, .invalidArgument)
            let fields = payload[start...].split(separator: 0, maxSplits: argumentCount, omittingEmptySubsequences: false)
            try Errno.require(fields.count == argumentCount + 1, .invalidArgument)
            let tail = fields[argumentCount]
            let records: SplitCollection<ArraySlice<UInt8>> = tail.lazy.split(separator: 0, omittingEmptySubsequences: false)
            let boundary = records.indices.first { index in
                let field = records[index]
                return field.isEmpty
                    || ((field.startIndex - start).isMultiple(of: alignment) && field.starts(with: "pfz=0x".utf8)
                        && records[index...].dropFirst().prefix(2).contains { $0.starts(with: "stack_guard=".utf8) })
            }
            return Invocation(
                arguments: fields.dropLast().map { String(decoding: $0, as: UTF8.self) }, environment: tail.isEmpty ? nil : Environment.variables(records[..<(boundary ?? records.endIndex)]))
        }
    }
}
