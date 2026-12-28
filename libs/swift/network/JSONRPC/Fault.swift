internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct Defect: Error { let error: any Error }

@TaggedEncodable(cases: .capitalized) private enum Reason: Sendable {
    case fail(error: EncodedError)
    case die(defect: EncodedError)
    case interrupt(fiberId: JSONValue = .null)

    init(_ error: any Error) {
        self =
            switch error {
            case let defect as Defect: .die(defect: EncodedError(defect.error))
            case is CancellationError: .interrupt()
            default: .fail(error: EncodedError(error))
            }
    }
}

struct Fault: Encodable, Sendable {
    fileprivate static let cause = "Cause"

    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case code
        case message
        case data
    }

    let code: JSONRPCError.ErrorObject.Code
    private let tag: String?
    private let message: String
    private let data: (any Encodable & Sendable)?

    fileprivate init(_ code: JSONRPCError.ErrorObject.Code, tag: String? = nil, _ message: String, data: (any Encodable & Sendable)? = nil) {
        (self.code, self.tag, self.message, self.data) = (code, tag, message, data)
    }

    init?(_ failure: any Error, in dialect: Dialect) {
        let error = (failure as? Defect)?.error ?? failure
        let message = error.causes(maximumDepth: 0).map(\.message).joined()
        switch (dialect.failures, error) {
        case (_, JSONRPCError.refused(let object)): self.init(object.code, object.message, data: object.data)
        case (.causes, _): self.init(.init(rawValue: 0), tag: Self.cause, message, data: [Reason(failure)])
        case (.errorObjects(let code?), is CancellationError): self.init(code, message)
        case (.errorObjects(nil), is CancellationError): return nil
        case (.errorObjects, JSONRPCError.malformed(let method, let failure)) where failure.isUnreadKey: self.init(JSONRPCError.methodNotFound(method), in: dialect)
        case (.errorObjects, JSONRPCError.malformed): self.init(.invalidParams, message, data: EncodedError(error))
        case (.errorObjects, _): self.init(.internalError, message, data: EncodedError(error))
        }
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(tag, forKey: .tag)
        try fields.encode(code, forKey: .code)
        try fields.encode(message, forKey: .message)
        switch data {
        case let data?: try fields.encode(data, forKey: .data)
        case nil: return
        }
    }
}

struct Refusal: Decodable {
    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case message
        case data
    }

    @TaggedDecodable(cases: .capitalized) fileprivate enum Reason {
        case fail(error: JSONValue = .null)
        case die(defect: JSONValue = .null)
        case interrupt
    }

    let failure: JSONRPCError

    init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try? fields.decode(String.self, forKey: .tag)
        let reasons = try tag == Fault.cause ? fields.decode([Reason].self, forKey: .data) : []
        let message = try fields.decode(String.self, forKey: .message)
        let failures = reasons.map { reason -> JSONRPCError in
            switch reason {
            case .fail(let error): .failed(message: message, error)
            case .die(let defect): .died(message: message, defect)
            case .interrupt: .interrupted
            }
        }
        failure = try JSONRPCError(failures) ?? .refused(JSONRPCError.ErrorObject(from: decoder))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Wire {
    func refusal(_ id: JSONValue, by error: any Error) throws(JSONRPCError) -> (message: Data, code: JSONRPCError.ErrorObject.Code)? {
        func encode(_ fault: Fault) throws(JSONRPCError) -> (message: Data, code: JSONRPCError.ErrorObject.Code) { (try encoded(Message<JSONValue>.failure(id: id, error: fault)), fault.code) }
        do throws(JSONRPCError) { return try Fault(error, in: dialect).map(encode) } catch { return try encode(Fault(.internalError, error.reason.name)) }
    }
}

extension DecodingError {
    fileprivate var context: Context? {
        switch self {
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .keyNotFound(_, let context), .dataCorrupted(let context): context
        @unknown default: nil
        }
    }

    fileprivate var isUnreadKey: Bool { context.map { context in context.codingPath.isEmpty && context.underlyingError == nil } ?? false }
}
