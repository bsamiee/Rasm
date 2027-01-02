internal import Concurrency
internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct Fault: Encodable, Sendable {
    fileprivate enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case code
        case message
        case data
    }

    fileprivate enum Tag: String, Encodable {
        case cause = "Cause"
        case defect = "Defect"
    }

    let code: JSONRPCError.ErrorObject.Code
    private let tag: Tag?
    private let message: String
    private let data: (any Encodable & Sendable)?

    init?(_ failure: any Error, in dialect: Dialect) {
        let error = (failure as? Defect)?.error ?? failure
        var message: String { error.encodedMessage }
        switch (dialect.failures, failure) {
        case (_, JSONRPCError.refused(let object)): self.init(object.code, object.message, data: object.data)
        case (.causes, _): self.init(.init(rawValue: 0), tag: .cause, message, data: [Cause(failure)])
        case (.errorObjects(let code?), _) where failure.isCancellation: self.init(code, message)
        case (.errorObjects(nil), _) where failure.isCancellation: return nil
        case (.errorObjects, JSONRPCError.malformed): self.init(.invalidParams, message, data: EncodedError(error))
        case (.errorObjects, _): self.init(.internalError, message, data: EncodedError(error))
        }
    }

    fileprivate init(_ code: JSONRPCError.ErrorObject.Code, tag: Tag? = nil, _ message: String, data: (any Encodable & Sendable)? = nil) {
        (self.code, self.tag, self.message, self.data) = (code, tag, message, data)
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(tag, forKey: .tag)
        try fields.encode(code, forKey: .code)
        try fields.encode(message, forKey: .message)
        try data?.encode(to: fields.superEncoder(forKey: .data))
    }
}

@TaggedCodable(cases: .capitalized) private enum Cause<Value: Sendable>: Sendable {
    case fail(error: Value?)
    case die(defect: Value?)
    case interrupt(fiberId: JSONValue = .null)

    init(_ error: any Error) where Value == EncodedError {
        self =
            switch error {
            case let defect as Defect: .die(defect: EncodedError(defect.error))
            case _ where error.isCancellation: .interrupt()
            default: .fail(error: EncodedError(error))
            }
    }
}

struct Defect: Error { let error: any Error }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Envelope {
    func failure() -> JSONRPCError {
        do {
            let details = try fields.nestedContainer(keyedBy: Fault.CodingKeys.self, forKey: .error)
            let tagged = dialect.failures == .causes && details.contains(.tag)
            let tag = try tagged ? details.superDecoder(forKey: .tag).singleValueContainer().decodeIfMatching(String.self).flatMap(Fault.Tag.init(rawValue:)) : nil
            let code = try details.decode(JSONRPCError.ErrorObject.Code.self, forKey: .code)
            let message = try details.decode(String.self, forKey: .message)
            switch tag {
            case .cause? where !isUncorrelated:
                let causes = try details.decode([Cause<JSONValue>].self, forKey: .data).map { cause -> JSONRPCError in
                    switch cause {
                    case .fail(let error): .failed(message: message, error ?? .null)
                    case .die(let defect): .died(message: message, defect ?? .null)
                    case .interrupt: .interrupted
                    }
                }
                return JSONRPCError(causes) ?? .refused(.init(code: code, message: message, data: .array([])))
            default:
                let data = try details.stated(JSONValue.self, at: .data)
                return switch (tag, data) {
                case (.defect?, let data?) where isUncorrelated && code == .internalError: .died(message: message, data)
                default: .refused(.init(code: code, message: message, data: data))
                }
            }
        } catch { return JSONRPCError(error) }
    }
}

extension Wire {
    func refusal(_ id: Envelope.ID?, by error: any Error) throws(JSONRPCError) -> (message: Data, code: JSONRPCError.ErrorObject.Code)? {
        func encode(_ fault: Fault) throws(JSONRPCError) -> (message: Data, code: JSONRPCError.ErrorObject.Code) {
            (try encoded(Message<JSONValue>(jsonrpc: dialect.version, id: id, error: fault)), fault.code)
        }
        do throws(JSONRPCError) { return try Fault(error, in: dialect).map(encode) } catch { return try encode(Fault(.internalError, error.reason.name)) }
    }
}
