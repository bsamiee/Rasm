internal import Foundation
internal import VisionRecognition

// --- [TYPES] ---------------------------------------------------------------------------

enum DarwinExportsError: Error, Encodable, Sendable {
    case malformed(DecodingError)
    case unsupported(requested: [Locale.Language], supported: [Locale.Language])
    case cancelled
    case vision(NSError)
    case encoding(EncodingError)

    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case reason
        case values
        case message
    }

    init(_ error: VisionRecognitionError) {
        self =
            switch error.reason {
            case .unsupportedLanguages(let requested, let supported): .unsupported(requested: requested, supported: supported)
            case .cancelled: .cancelled
            case .vision(let underlying): .vision(underlying)
            }
    }

    private var wire: (reason: String, values: [String], message: String) {
        switch self {
        case .malformed(let error):
            let detail = Self.describeCodingError(error)
            return ("malformed", [detail], "malformed \(detail)")
        case .unsupported(let requested, let supported):
            let values = requested.map(\.minimalIdentifier)
            return ("unsupported", values, "unsupported \(values.joined(separator: ", ")) (supported: \(supported.map(\.minimalIdentifier).joined(separator: ", ")))")
        case .cancelled: return ("cancelled", [], "cancelled")
        case .vision(let error):
            let detail = error.localizedDescription
            return ("vision", [detail], "vision \(detail)")
        case .encoding(let error):
            let detail = Self.describeCodingError(error)
            return ("encoding", [detail], "encoding \(detail)")
        }
    }

    private static func describeCodingError(_ error: any Error) -> String {
        let bridged = error as NSError
        let detail: String? =
            switch error {
            case DecodingError.keyNotFound(_, let context), DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context), DecodingError.dataCorrupted(let context):
                context.debugDescription
            case EncodingError.invalidValue(_, let context): context.debugDescription
            default: bridged.userInfo[NSDebugDescriptionErrorKey] as? String
            }
        return switch detail {
        case let text? where !text.isEmpty && !bridged.localizedDescription.isEmpty: "\(bridged.localizedDescription) \(text)"
        case let text? where !text.isEmpty: text
        default: bridged.localizedDescription
        }
    }

    func encode(to encoder: any Encoder) throws(EncodingError) {
        let (reason, values, message) = wire
        do {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("DarwinExportsError", forKey: .tag)
            try container.encode(reason, forKey: .reason)
            try container.encode(values, forKey: .values)
            try container.encode(message, forKey: .message)
        } catch { throw error as? EncodingError ?? .invalidValue(self, .init(codingPath: encoder.codingPath, debugDescription: "", underlyingError: error)) }
    }

    static func catching<Value: ~Copyable, Failure: Error>(as transform: (Failure) -> Self, _ body: () throws(Failure) -> Value) throws(Self) -> Value {
        do throws(Failure) { return try body() } catch { throw transform(error) }
    }

    static func catching<Value: ~Copyable, Failure: Error>(as transform: (Failure) -> Self, _ body: () async throws(Failure) -> Value) async throws(Self) -> Value {
        do throws(Failure) { return try await body() } catch { throw transform(error) }
    }
}
