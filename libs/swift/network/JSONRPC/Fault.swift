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
            case _ where error.isCancellation: .interrupt()
            default: .fail(error: EncodedError(error))
            }
    }
}

struct Fault: Encodable, Sendable {
    fileprivate enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case code
        case message
        case data
    }

    fileprivate enum Tag: String, Codable {
        case cause = "Cause"
        case defect = "Defect"
    }

    let code: JSONRPCError.ErrorObject.Code
    private let tag: Tag?
    private let message: String
    private let data: (any Encodable & Sendable)?

    fileprivate init(_ code: JSONRPCError.ErrorObject.Code, tag: Tag? = nil, _ message: String, data: (any Encodable & Sendable)? = nil) {
        (self.code, self.tag, self.message, self.data) = (code, tag, message, data)
    }

    init?(_ failure: any Error, in dialect: Dialect) {
        let error = (failure as? Defect)?.error ?? failure
        let message = error.encodedMessage
        switch (dialect.failures, failure) {
        case (_, JSONRPCError.refused(let object)): self.init(object.code, object.message, data: object.data)
        case (.causes, _): self.init(.init(rawValue: 0), tag: .cause, message, data: [Reason(failure)])
        case (.errorObjects(let code?), _) where failure.isCancellation: self.init(code, message)
        case (.errorObjects(nil), _) where failure.isCancellation: return nil
        case (.errorObjects, JSONRPCError.malformed): self.init(.invalidParams, message, data: EncodedError(error))
        case (.errorObjects, _): self.init(.internalError, message, data: EncodedError(error))
        }
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(tag, forKey: .tag)
        try fields.encode(code, forKey: .code)
        try fields.encode(message, forKey: .message)
        try data.map { data in try fields.encode(data, forKey: .data) }
    }
}

struct Refusal: DecodableWithConfiguration {
    @TaggedDecodable(cases: .capitalized) fileprivate enum Reason {
        case fail(error: JSONValue = .null)
        case die(defect: JSONValue = .null)
        case interrupt
    }

    let failure: JSONRPCError

    init(from decoder: any Decoder, configuration envelope: Envelope) throws(any Error) {
        let fields = try decoder.container(keyedBy: Fault.CodingKeys.self)
        let object = try JSONRPCError.ErrorObject(from: decoder)
        let tag = envelope.dialect.failures == .causes ? try? fields.decode(Fault.Tag.self, forKey: .tag) : nil
        failure =
            switch (tag, envelope.isUncorrelated, object.data) {
            case (.cause?, false, _):
                try JSONRPCError(
                    fields.decode([Reason].self, forKey: .data).map { reason -> JSONRPCError in
                        switch reason {
                        case .fail(let error): .failed(message: object.message, error)
                        case .die(let defect): .died(message: object.message, defect)
                        case .interrupt: .interrupted
                        }
                    }) ?? .refused(object)
            case (.defect?, true, let data?) where object.code == .internalError: .died(message: object.message, data)
            default: .refused(object)
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Error {
    var isCancellation: Bool {
        switch self as any Error {
        case is CancellationError, JSONRPCError.cancelled: true
        default: false
        }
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
