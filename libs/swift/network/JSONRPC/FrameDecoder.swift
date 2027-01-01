internal import Concurrency
internal import Encoding
internal import Foundation
internal import NIOCore

// --- [TYPES] ---------------------------------------------------------------------------

struct FrameDecoder: NIOSingleStepByteToMessageDecoder, Sendable {
    private enum Frame: Equatable {
        case line, diagnostic, header
        case body(Int)
    }

    private let limit: Int
    private var frame: Frame
    private var scanned = 0

    init(_ framing: Dialect.Framing, limit: Int) { (frame, self.limit) = (framing == .lines ? .line : .header, limit) }
    init(diagnostics limit: Int) { (frame, self.limit) = (.diagnostic, limit) }

    mutating func decode(buffer: inout ByteBuffer) throws(JSONRPCError) -> ByteBuffer? {
        let length: Int?
        switch frame {
        case .line, .diagnostic: return try line(in: &buffer)
        case .header: length = try header(in: &buffer)
        case .body(let announced): length = announced
        }
        return length.flatMap { count in
            let body = buffer.readSlice(length: count)
            frame = body == nil ? .body(count) : .header
            return body
        }
    }

    mutating func decodeLast(buffer: inout ByteBuffer, seenEOF: Bool) throws(JSONRPCError) -> ByteBuffer? {
        switch (try decode(buffer: &buffer), frame) {
        case (let message?, _): return message
        case (nil, .line), (nil, .diagnostic):
            try admit(buffer.readableBytes)
            return buffer.readableBytes > 0 ? buffer.readSlice(length: buffer.readableBytes) : nil
        case (nil, .header) where buffer.readableBytes == 0: return nil
        case (nil, _) where seenEOF:
            try JSONRPCError.checkCancellation()
            throw .decoding(.dataCorrupted(.init(codingPath: [], debugDescription: "The input ended within a \(Dialect.Framing.lengthField) frame")))
        default: return nil
        }
    }

    private mutating func line(in buffer: inout ByteBuffer) throws(JSONRPCError) -> ByteBuffer? {
        let bytes = buffer.readableBytesView
        let split = frame == .diagnostic && bytes.count > limit
        let searchable = split ? bytes.prefix(limit + 1) : bytes
        switch searchable.dropFirst(scanned).firstIndex(of: UInt8(ascii: "\n")) {
        case let end?:
            let ending = frame == .diagnostic ? 0 : bytes[..<end].last == UInt8(ascii: "\r") ? 2 : 1
            let length = end + 1 - ending - bytes.startIndex
            try admit(length)
            scanned = 0
            defer { buffer.moveReaderIndex(forwardBy: ending) }
            return buffer.readSlice(length: length)
        case nil where split:
            let boundaries = bytes.indices.dropFirst()
            func startsScalar(_ index: Int) -> Bool { !UTF8.isContinuation(bytes[index]) }
            let end = boundaries.prefix(limit).last(where: startsScalar) ?? boundaries.prefix(4).first(where: startsScalar)
            let boundary: Int? = end.map { bytes[$0] == UInt8(ascii: "\n") ? $0 + 1 : $0 } ?? (bytes.count >= 4 ? bytes.startIndex + max(limit, 4) : nil)
            scanned = 0
            return boundary.flatMap { buffer.readSlice(length: $0 - bytes.startIndex) }
        case nil:
            try admit(bytes.count - (bytes.last == UInt8(ascii: "\r") ? 1 : 0))
            scanned = bytes.count
            return nil
        }
    }

    private mutating func header(in buffer: inout ByteBuffer) throws(JSONRPCError) -> Int? {
        let separator = Dialect.Framing.separator.utf8
        let bytes = buffer.readableBytesView.prefix(max(0, limit))
        switch bytes.dropFirst(max(0, scanned - separator.count + 1)).firstRange(of: separator) {
        case nil:
            try admit(buffer.readableBytes)
            scanned = buffer.readableBytes
            return nil
        case let end?:
            let length = try Dialect.Framing.length(in: bytes[..<end.lowerBound])
            try admit(length)
            scanned = 0
            buffer.moveReaderIndex(to: end.upperBound)
            return length
        }
    }

    private func admit(_ length: Int) throws(JSONRPCError) { try JSONRPCError.require(frame == .diagnostic || length == 0 || length <= limit, .overflow(limit: limit)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dialect.Framing {
    fileprivate static let lengthField = "Content-Length"
    fileprivate static let separator = "\r\n\r\n"

    func framed(_ message: Data) -> ByteBuffer {
        let (header, trailer) =
            switch self {
            case .lines: ("", "\n")
            case .contentLength: ("\(Self.lengthField): \(message.count)\(Self.separator)", "")
            }
        var frame = ByteBufferAllocator().buffer(capacity: header.utf8.count + message.count + trailer.utf8.count)
        frame.writeString(header)
        frame.writeBytes(message.bytes)
        frame.writeString(trailer)
        return frame
    }

    fileprivate static func length(in header: ByteBufferView) throws(JSONRPCError) -> Int {
        let invalid = JSONRPCError.decoding(.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid \(lengthField) frame header")))
        let lines = header.split(separator: "\r\n".utf8, omittingEmptySubsequences: false)
        let fields = try JSONRPCError.catching {
            try lines.reduce((length: Int?.none, typed: false)) { fields, line in
                let colon = try JSONRPCError.require(line.firstIndex(of: UInt8(ascii: ":")), or: invalid)
                let name = line[..<colon]
                let bytes = line[(colon + 1)...]
                try JSONRPCError.require(!name.isEmpty && name.allSatisfy(token) && bytes.allSatisfy { $0 == 9 || (32...126).contains($0) }, invalid)
                let value = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                return switch String(decoding: name, as: UTF8.self).lowercased() {
                case lengthField.lowercased(): (try JSONRPCError.require(fields.length == nil && value.allSatisfy(\.isWholeNumber) ? Int(value) : nil, or: invalid), fields.typed)
                case "content-type" where !fields.typed && accepts(value): (fields.length, true)
                case "content-type": throw invalid
                default: fields
                }
            }
        }
        return try JSONRPCError.require(fields.length, or: invalid)
    }

    private static func token(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || "!#$%&'*+-.^_~`|".utf8.contains(byte) }

    private static func accepts(_ type: String) -> Bool {
        let media = type.prefix { $0 != ";" }
        let parts = media.trimmingCharacters(in: .whitespaces).utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        let suffix = type[media.endIndex...]
        let parameters = suffix.matches(of: #/;[ \t]*([!#$%&'*+.^_`|~a-zA-Z0-9-]+)[ \t]*=[ \t]*([!#$%&'*+.^_`|~a-zA-Z0-9-]+|"(?:[^"\\]|\\.)*")[ \t]*/#)
        let charsets = parameters.filter { $0.output.1.lowercased() == "charset" }.map { parameter in
            let value = parameter.output.2
            return (value.first == "\"" ? value.dropFirst().dropLast().replacing(/\\(.)/) { escape in escape.output.1 } : value).lowercased()
        }
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(token) } && parameters.reduce(0) { size, match in size + match.output.0.utf8.count } == suffix.utf8.count
            && charsets.count <= 1 && charsets.allSatisfy(["utf-8", "utf8"].contains)
    }
}
