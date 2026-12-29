internal import Concurrency
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import NIOCore

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Dialect: Equatable, Sendable {
    public enum Framing: Sendable {
        case lines
        case contentLength
    }

    public enum Failures: Equatable, Sendable {
        case causes
        case errorObjects(cancelled: JSONRPCError.ErrorObject.Code?)
    }

    public static let standard = Self()
    public static let effect = Self(cancel: "@effect/rpc/Interrupt", acknowledge: "@effect/rpc/Ack", idKey: "requestId", failures: .causes)
    public static let languageServer = Self(framing: .contentLength, cancel: "$/cancelRequest", failures: .errorObjects(cancelled: .requestCancelled))
    public static let modelContext = Self(cancel: "notifications/cancelled", idKey: "requestId")

    public var framing: Framing = .lines
    public var cancel: String? = nil
    public var acknowledge: String? = nil
    public var idKey: String = "id"
    public var failures: Failures = .errorObjects(cancelled: nil)

    func message(_ method: String?, about id: JSONValue) -> Message<[String: JSONValue]>? { method.map { method in .call(id: nil, method: method, params: [idKey: id]) } }

    func target(of envelope: Envelope) throws(any Error) -> JSONValue? {
        switch try envelope.hasParams {
        case true: try envelope.fields.nestedContainer(keyedBy: StringCodingKey.self, forKey: .params).stated(JSONValue.self, at: StringCodingKey(stringValue: idKey))
        case false: nil
        }
    }
}

struct FrameDecoder: NIOSingleStepByteToMessageDecoder, Sendable {
    private let framing: Dialect.Framing
    private let limit: Int
    private let diagnostics: Bool
    private var scanned = 0
    private var announced: Int?

    init(_ framing: Dialect.Framing, limit: Int, diagnostics: Bool = false) { (self.framing, self.limit, self.diagnostics) = (framing, limit, diagnostics) }

    mutating func decode(buffer: inout ByteBuffer) throws(JSONRPCError) -> ByteBuffer? {
        switch (framing, announced) {
        case (.lines, _): try line(in: &buffer)
        case (.contentLength, nil): try header(in: &buffer).flatMap { length throws(JSONRPCError) in try body(of: length, in: &buffer) }
        case (.contentLength, let length?): try body(of: length, in: &buffer)
        }
    }

    mutating func decodeLast(buffer: inout ByteBuffer, seenEOF: Bool) throws(JSONRPCError) -> ByteBuffer? {
        let rest = try decode(buffer: &buffer)
        switch (framing, rest) {
        case (.lines, nil) where buffer.readableBytes > 0: return buffer.readSlice(length: buffer.readableBytes)
        case (.contentLength, nil) where seenEOF && (announced != nil || buffer.readableBytes > 0):
            try JSONRPCError.checkCancellation()
            throw .decoding(.dataCorrupted(.init(codingPath: [], debugDescription: "The input ended within a \(Dialect.Framing.lengthField) frame")))
        default: return rest
        }
    }

    private mutating func line(in buffer: inout ByteBuffer) throws(JSONRPCError) -> ByteBuffer? {
        let bytes = buffer.readableBytesView
        let newline = UInt8(ascii: "\n")
        let prefix = bytes.prefix(limit < bytes.count ? max(0, limit + 1) : bytes.count)
        switch prefix.dropFirst(scanned).firstIndex(of: newline) {
        case let end?:
            scanned = 0
            defer { buffer.moveReaderIndex(forwardBy: diagnostics ? 0 : 1) }
            return buffer.readSlice(length: end - bytes.startIndex + (diagnostics ? 1 : 0))
        case nil where diagnostics && bytes.count > limit:
            scanned = 0
            let scalarLimit = 4
            let boundary = prefix.dropFirst().lastIndex { !UTF8.isContinuation($0) } ?? bytes.dropFirst().prefix(scalarLimit).firstIndex { !UTF8.isContinuation($0) }
            switch boundary {
            case let end?: return buffer.readSlice(length: end - bytes.startIndex + (bytes[end] == newline ? 1 : 0))
            case nil: return bytes.count > scalarLimit ? buffer.readSlice(length: scalarLimit) : nil
            }
        case nil:
            try admit(bytes.count)
            scanned = bytes.count
            return nil
        }
    }

    private mutating func header(in buffer: inout ByteBuffer) throws(JSONRPCError) -> Int? {
        let separator = Dialect.Framing.separator.utf8
        let header = buffer.readableBytesView.prefix(max(0, limit)).dropFirst(max(0, scanned - separator.count))
        switch header.firstRange(of: separator) {
        case nil:
            try admit(buffer.readableBytes)
            scanned = buffer.readableBytes
            return nil
        case let end?:
            let size = end.upperBound - buffer.readerIndex
            scanned = 0
            let fields = buffer.readString(length: size)?.split(whereSeparator: \.isNewline).lazy.map { field in field.split(separator: ":", maxSplits: 1) }
            let length = fields?.first { field in field.first?.caseInsensitiveCompare(Dialect.Framing.lengthField) == .orderedSame }?.last.flatMap { text in
                UInt(text.trimmingCharacters(in: .whitespaces)).flatMap(Int.init(exactly:))
            }
            switch length {
            case let length?: return length
            case nil: throw .decoding(.dataCorrupted(.init(codingPath: [], debugDescription: "A message header states no \(Dialect.Framing.lengthField)")))
            }
        }
    }

    private mutating func body(of length: Int, in buffer: inout ByteBuffer) throws(JSONRPCError) -> ByteBuffer? {
        try admit(length)
        let body = buffer.readSlice(length: length)
        announced = body == nil ? length : nil
        return body
    }

    private func admit(_ length: Int) throws(JSONRPCError) {
        switch length {
        case ...limit: ()
        default: throw .overflow(limit: limit)
        }
    }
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
}
