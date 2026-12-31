internal import Concurrency
internal import Encoding
internal import Foundation
internal import NIOCore

// --- [TYPES] ---------------------------------------------------------------------------

struct FrameDecoder: NIOSingleStepByteToMessageDecoder, Sendable {
    private let framing: Dialect.Framing
    private let limit: Int
    private var scanned = 0
    private var announced: Int?

    init(_ framing: Dialect.Framing, limit: Int) { (self.framing, self.limit) = (framing, limit) }

    mutating func decode(buffer: inout ByteBuffer) throws(JSONRPCError) -> ByteBuffer? {
        switch (framing, announced) {
        case (.lines, _): try line(in: &buffer)
        case (.contentLength, nil): try header(in: &buffer).flatMap { body(of: $0, in: &buffer) }
        case (.contentLength, let length?): body(of: length, in: &buffer)
        }
    }

    mutating func decodeLast(buffer: inout ByteBuffer, seenEOF: Bool) throws(JSONRPCError) -> ByteBuffer? {
        let rest = try decode(buffer: &buffer)
        switch (framing, rest) {
        case (.lines, nil) where buffer.readableBytes > 0:
            try admit(buffer.readableBytes)
            return buffer.readSlice(length: buffer.readableBytes)
        case (.contentLength, nil) where seenEOF && (announced != nil || buffer.readableBytes > 0):
            try JSONRPCError.checkCancellation()
            throw .decoding(.dataCorrupted(.init(codingPath: [], debugDescription: "The input ended within a \(Dialect.Framing.lengthField) frame")))
        default: return rest
        }
    }

    private mutating func line(in buffer: inout ByteBuffer) throws(JSONRPCError) -> ByteBuffer? {
        let bytes = buffer.readableBytesView
        switch bytes.dropFirst(scanned).firstIndex(of: UInt8(ascii: "\n")) {
        case let end?:
            let ending = bytes[..<end].last == UInt8(ascii: "\r") ? 2 : 1
            let length = end + 1 - ending - bytes.startIndex
            try admit(length)
            scanned = 0
            defer { buffer.moveReaderIndex(forwardBy: ending) }
            return buffer.readSlice(length: length)
        case nil:
            try admit(bytes.count - (bytes.last == UInt8(ascii: "\r") ? 1 : 0))
            scanned = bytes.count
            return nil
        }
    }

    private mutating func header(in buffer: inout ByteBuffer) throws(JSONRPCError) -> Int? {
        let separator = Dialect.Framing.separator.utf8
        let bytes = buffer.readableBytesView.prefix(max(0, limit))
        switch bytes.dropFirst(max(0, scanned - separator.count)).firstRange(of: separator) {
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

    private mutating func body(of length: Int, in buffer: inout ByteBuffer) -> ByteBuffer? {
        let body = buffer.readSlice(length: length)
        announced = body == nil ? length : nil
        return body
    }

    private func admit(_ length: Int) throws(JSONRPCError) { try JSONRPCError.require(length == 0 || length <= limit, .overflow(limit: limit)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dialect.Framing {
    fileprivate static let lengthField = "Content-Length"
    fileprivate static let separator = "\r\n\r\n"
    private nonisolated(unsafe) static let field = /([^\s:]+):[ \t]*([\t -~]*?)[ \t]*/
    private nonisolated(unsafe) static let charset = /(?i);\s*charset\s*=\s*"?([^";\s]*)"?/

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

    fileprivate static func length(in header: some Sequence<UInt8>) throws(JSONRPCError) -> Int {
        let lines = String(validating: header, as: Unicode.ASCII.self)?.split(separator: "\r\n", omittingEmptySubsequences: false) ?? []
        let fields = lines.compactMap { line in unsafe line.wholeMatch(of: field).map { (name: $0.output.1.lowercased(), value: $0.output.2) } }
        func values(of name: String) -> [Substring] { fields.filter { $0.name == name.lowercased() }.map(\.value) }
        let (lengths, types) = (values(of: lengthField), values(of: "Content-Type"))
        let encodings = types.flatMap { type in unsafe type.matches(of: charset).map { $0.output.1.lowercased() } }
        let isReadable = fields.count == lines.count && lengths.count == 1 && types.count <= 1 && encodings.allSatisfy(["utf-8", "utf8"].contains)
        let length = isReadable && lengths[0].allSatisfy(\.isWholeNumber) ? Int(lengths[0]) : nil
        return try JSONRPCError.require(length, or: .decoding(.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid \(lengthField) frame header"))))
    }
}
