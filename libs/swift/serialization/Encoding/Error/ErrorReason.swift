// --- [TYPES] ---------------------------------------------------------------------------

public protocol ErrorReason: Equatable {
    static var errorTag: String { get }
    var wireCase: (label: String, words: String, values: [String]) { get }
    var underlyingErrors: [any Error] { get }
    func errorDescription(for subject: String) -> String?
    func recoverySuggestion(for subject: String) -> String?
}

public protocol ClassifyingReason: ErrorReason, Sendable {
    init(classifying error: any Error)
    static func lifting(_ error: any Error, subject: String) -> DomainError<Self>?
}

extension ErrorReason {
    public var underlyingErrors: [any Error] { [] }

    public func errorDescription(for _: String) -> String? { nil }

    public func recoverySuggestion(for _: String) -> String? { nil }

    static func formatDescription(words: String, values: [String]) -> String { values.isEmpty ? words : "\(words) \(values.joined(separator: ", "))" }

    var formattedDescription: String {
        let (_, words, values) = wireCase
        return Self.formatDescription(words: words, values: values)
    }
}

extension ClassifyingReason { public static func lifting(_: any Error, subject _: String) -> DomainError<Self>? { nil } }

// --- [OPERATIONS] ----------------------------------------------------------------------

@attached(extension, conformances: ErrorReason, Equatable, Sendable, names: named(errorTag), named(wireCase), named(underlyingErrors)) public macro ErrorReason(tag: String? = nil) =
    #externalMacro(module: "CodingMacros", type: "ErrorReasonMacro")
