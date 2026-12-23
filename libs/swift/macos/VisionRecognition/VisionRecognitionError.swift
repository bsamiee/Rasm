public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct VisionRecognitionError: CustomNSError, Error, LocalizedError, Sendable {
    public enum Reason: Equatable, Sendable {
        case unsupportedLanguages(requested: [Locale.Language], supported: [Locale.Language])
        case cancelled
        case vision(NSError)
    }

    public let reason: Reason

    public init(_ reason: Reason) { self.reason = reason }

    public static var errorDomain: String { "VisionRecognitionError" }

    public var errorDescription: String? {
        switch reason {
        case .unsupportedLanguages(let requested, let supported):
            "unsupported languages \(requested.map(\.minimalIdentifier).joined(separator: ", ")) (supported: \(supported.map(\.minimalIdentifier).joined(separator: ", ")))"
        case .cancelled: "cancelled"
        case .vision(let underlying): underlying.localizedDescription
        }
    }

    public var errorCode: Int {
        switch reason {
        case .unsupportedLanguages: 1
        case .cancelled: 2
        case .vision: 3
        }
    }

    public var errorUserInfo: [String: Any] {
        switch reason {
        case .vision(let underlying): [NSUnderlyingErrorKey: underlying]
        case .unsupportedLanguages, .cancelled: [:]
        }
    }

    public static func catching<Value: ~Copyable, Failure: Error>(as reason: (Failure) -> Reason, _ body: () async throws(Failure) -> Value) async throws(Self) -> Value {
        do throws(Failure) { return try await body() } catch { throw .init(reason(error)) }
    }
}
