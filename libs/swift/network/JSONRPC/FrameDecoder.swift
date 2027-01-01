internal import Concurrency
internal import Darwin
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
    init(diagnostics limit: Int) { (frame, self.limit) = (.diagnostic, max(1, limit)) }

    mutating func decode(buffer: inout ByteBuffer) throws(JSONRPCError) -> ByteBuffer? {
        let length: Int
        switch frame {
        case .line, .diagnostic: return try line(in: &buffer)
        case .body(let announced): length = announced
        case .header:
            let boundary = try separator(in: buffer.readableBytesSpan)
            switch boundary {
            case nil: return nil
            case let range?:
                var header = buffer.readableBytesView.prefix(range.lowerBound)
                length = try header.contentLength()
                try admit(length)
                buffer.moveReaderIndex(forwardBy: range.upperBound)
            }
        }
        let body = buffer.readSlice(length: length)
        frame = body == nil ? .body(length) : .header
        return body
    }

    mutating func decodeLast(buffer: inout ByteBuffer, seenEOF: Bool) throws(JSONRPCError) -> ByteBuffer? {
        switch (try decode(buffer: &buffer), frame) {
        case (let message?, _): return message
        case (nil, .line), (nil, .diagnostic):
            try admit(buffer.readableBytes)
            scanned = 0
            return buffer.readableBytes > 0 ? buffer.readSlice(length: buffer.readableBytes) : nil
        case (nil, .header) where buffer.readableBytes == 0: return nil
        case (nil, _) where seenEOF:
            try JSONRPCError.checkCancellation()
            throw .decoding(.dataCorrupted(.init(codingPath: [], debugDescription: "The input ended within a \(Dialect.Framing.lengthField) frame")))
        default: return nil
        }
    }

    private mutating func separator(in bytes: borrowing RawSpan) throws(JSONRPCError) -> Range<Int>? {
        let width = MemoryLayout.size(ofValue: Dialect.Framing.separator)
        let starts = bytes.byteOffsets.prefix(max(0, limit)).dropLast(width - 1)
        switch starts.dropFirst(scanned).first(where: { bytes.load(fromByteOffset: $0, as: UInt32.self, .bigEndian) == Dialect.Framing.separator }) {
        case nil:
            try admit(bytes.byteCount)
            scanned = starts.count
            return nil
        case let offset?:
            scanned = 0
            return offset..<(offset + width)
        }
    }

    private mutating func line(in buffer: inout ByteBuffer) throws(JSONRPCError) -> ByteBuffer? {
        let bytes = buffer.readableBytesView
        let diagnostic = frame == .diagnostic
        let searchable = bytes.prefix(min(bytes.count, max(0, limit)) + (diagnostic ? 1 : 2))
        switch searchable.dropFirst(scanned).firstIndex(of: Dialect.Framing.newline) {
        case let end?:
            let line = bytes[..<end]
            let length = diagnostic ? line.count + 1 : line.count - (line.last == UInt8(ascii: "\r") ? 1 : 0)
            try admit(length)
            scanned = 0
            defer { buffer.moveReaderIndex(to: end + 1) }
            return buffer.readSlice(length: length)
        case nil where diagnostic && bytes.count > limit:
            let width = UTF8.EncodedScalar.capacity
            let boundaries = bytes.dropFirst()
            func startsScalar(_ byte: UInt8) -> Bool { !UTF8.isContinuation(byte) }
            let split = boundaries.prefix(limit).suffix(width).lastIndex(where: startsScalar) ?? boundaries.prefix(width).dropFirst(limit).firstIndex(where: startsScalar)
            let count = split.map { $0 - bytes.startIndex + (bytes[$0] == Dialect.Framing.newline ? 1 : 0) } ?? (bytes.count >= width ? max(limit, width) : nil)
            scanned = count == nil ? searchable.count : 0
            return count.flatMap { buffer.readSlice(length: $0) }
        case nil:
            try admit(bytes.count - (bytes.last == UInt8(ascii: "\r") ? 1 : 0))
            scanned = bytes.count
            return nil
        }
    }

    private func admit(_ length: Int) throws(JSONRPCError) { try JSONRPCError.require(frame == .diagnostic || length == 0 || length <= limit, .overflow(limit: limit)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ByteBufferView {
    private static let invalid = JSONRPCError.decoding(.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid \(Dialect.Framing.lengthField) frame header")))
    private static let lengthDigits = String(Int.max).utf8.count
    private static let quote = UInt8(ascii: "\"")
    private static let escape = UInt8(ascii: "\\")

    fileprivate mutating func contentLength() throws(JSONRPCError) -> Int {
        var length: Int?
        var hasType = false
        while !isEmpty {
            let field = try token()
            try JSONRPCError.require(popFirst() == UInt8(ascii: ":"), Self.invalid)
            whitespace()
            switch field {
            case let name where name.matches(Dialect.Framing.lengthField):
                let digits = read { isdigit(Int32($0)) != 0 }
                let significant = digits.drop { $0 == UInt8(ascii: "0") }
                try JSONRPCError.require(length == nil && !digits.isEmpty && significant.count <= Self.lengthDigits, Self.invalid)
                length = try JSONRPCError.require(significant.isEmpty ? 0 : Int(String(decoding: significant, as: UTF8.self)), or: Self.invalid)
                whitespace()
            case let name where name.matches("Content-Type"):
                try JSONRPCError.require(!hasType, Self.invalid)
                try mediaType()
                hasType = true
            default: read(while: Self.text)
            }
            try JSONRPCError.require(isEmpty || popFirst() == UInt8(ascii: "\r") && popFirst() == Dialect.Framing.newline, Self.invalid)
        }
        return try JSONRPCError.require(length, or: Self.invalid)
    }

    private mutating func mediaType() throws(JSONRPCError) {
        try token()
        try JSONRPCError.require(popFirst() == UInt8(ascii: "/"), Self.invalid)
        try token()
        whitespace()
        var hasCharset = false
        while first == UInt8(ascii: ";") {
            self = dropFirst()
            whitespace()
            let charset = try token().matches("charset")
            whitespace()
            try JSONRPCError.require(popFirst() == UInt8(ascii: "="), Self.invalid)
            whitespace()
            let value = try first == Self.quote ? quotedString() : token()
            try JSONRPCError.require(!charset || !hasCharset && (value.matches("utf-8") || value.matches("utf8")), Self.invalid)
            hasCharset = hasCharset || charset
            whitespace()
        }
    }

    private mutating func quotedString() throws(JSONRPCError) -> Self {
        self = dropFirst()
        let content = self
        while let end = firstIndex(where: { $0 == Self.quote || $0 == Self.escape || !Self.text($0) }) {
            self = self[(end + 1)...]
            switch content[end] {
            case Self.quote: return content[..<end]
            case Self.escape: try JSONRPCError.require(popFirst().map(Self.text) == true, Self.invalid)
            default: throw Self.invalid
            }
        }
        throw Self.invalid
    }

    private func matches(_ word: String) -> Bool {
        var value = makeIterator()
        return word.utf8.allSatisfy { expected in
            let next = value.next()
            let byte = next == Self.escape ? value.next() : next
            return byte.map { $0 == expected || tolower(Int32($0)) == tolower(Int32(expected)) } == true
        } && value.next() == nil
    }

    @discardableResult private mutating func token() throws(JSONRPCError) -> Self {
        let token = read { UTF8.isASCII($0) && (isalnum(Int32($0)) != 0 || "!#$%&'*+-.^_`|~".utf8.contains($0)) }
        try JSONRPCError.require(!token.isEmpty, Self.invalid)
        return token
    }

    private static func text(_ byte: UInt8) -> Bool { byte == UInt8(ascii: "\t") || (UInt8(ascii: " ")...UInt8(ascii: "~")).contains(byte) }

    private mutating func whitespace() { read { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") } }

    @discardableResult private mutating func read(while matches: (UInt8) -> Bool) -> Self {
        let head = prefix(while: matches)
        self = self[head.endIndex...]
        return head
    }
}

extension Dialect.Framing {
    fileprivate static let lengthField = "Content-Length"
    fileprivate static let newline = UInt8(ascii: "\n")
    fileprivate static let separator = "\r\n\r\n".utf8Span.span.bytes.load(fromByteOffset: 0, as: UInt32.self, .bigEndian)
    private static let prefix = lengthField + ": "

    func framed(_ message: Data) -> ByteBuffer {
        switch self {
        case .lines:
            var frame = ByteBufferAllocator().buffer(capacity: message.count + 1)
            frame.writeBytes(message.bytes)
            frame.writeInteger(Self.newline)
            return frame
        case .contentLength:
            let count = String(message.count)
            var frame = ByteBufferAllocator().buffer(capacity: Self.prefix.utf8.count + count.utf8.count + MemoryLayout.size(ofValue: Self.separator) + message.count)
            frame.writeString(Self.prefix)
            frame.writeString(count)
            frame.writeInteger(Self.separator)
            frame.writeBytes(message.bytes)
            return frame
        }
    }
}
