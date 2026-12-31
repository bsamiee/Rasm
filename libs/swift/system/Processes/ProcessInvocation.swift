internal import Darwin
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
            let area = try unsafe listKernel(of: UInt8.self) { buffer, size throws(Errno) in try unsafe controlBytes([CTL_KERN, KERN_PROCARGS2, pid], into: buffer, size: size) }
            return try Self.parseInvocation(from: area)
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
