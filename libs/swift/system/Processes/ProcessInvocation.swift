internal import Darwin
internal import Encoding
internal import Files
public import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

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
            let area: [UInt8]?
            do throws(Errno) {
                let bytes = try load(capacity)
                area = bytes.count == capacity && capacity < limit ? nil : bytes
            } catch where error == .noMemory && capacity < limit { area = nil }
            let bytes =
                switch area {
                case let bytes?: bytes
                case nil: try load(limit)
                }
            return try Self.parseInvocation(from: bytes)
        }
    }

    static func parseInvocation(from area: [UInt8]) throws(Errno) -> Invocation {
        let header = MemoryLayout<Int32>.size
        let alignment = MemoryLayout<user_addr_t>.size
        let argumentCount = area.count >= header ? Int(area.span.bytes.load(fromByteOffset: 0, as: Int32.self)) : -1
        let payload = area.dropFirst(header)
        switch (argumentCount, payload.firstIndex(of: 0)) {
        case (1, let end?) where end > payload.startIndex && payload[end...].elementsEqual([0, 0] + payload[..<end] + [0]):
            return Invocation(arguments: [String(decoding: payload[..<end], as: UTF8.self)], environment: nil)
        case (let count, let end?) where count >= 0 && end > payload.startIndex && area.last == 0:
            let pathLength = end - payload.startIndex
            let start = payload.startIndex + (pathLength / alignment + 1) * alignment
            let strings = payload.dropFirst(start - payload.startIndex).split(separator: 0, omittingEmptySubsequences: false).dropLast()
            let alignedZeroes = start <= payload.endIndex && payload[end..<start].allSatisfy { $0 == 0 }
            switch strings.count {
            case count... where alignedZeroes:
                let variables = strings.dropFirst(count)
                let apple = variables.indices.first { index in
                    let field = variables[index]
                    let aligned = (field.startIndex - payload.startIndex).isMultiple(of: alignment)
                    return aligned && field.starts(with: "pfz=0x".utf8) && variables[index...].dropFirst().prefix(2).contains { $0.starts(with: "stack_guard=".utf8) }
                }
                let padding = variables.lastIndex { !$0.isEmpty }.map(variables.index(after:)) ?? variables.startIndex
                let environment = (apple ?? (padding < variables.endIndex ? padding : nil)).map { end in Environment.variables(variables[..<end]) }
                return Invocation(arguments: strings.prefix(count).map { argument in String(decoding: argument, as: UTF8.self) }, environment: environment)
            default: throw .invalidArgument
            }
        default: throw .invalidArgument
        }
    }
}
