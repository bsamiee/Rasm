// --- [TYPES] ---------------------------------------------------------------------------

public protocol ErrorReason: Equatable {
    static var errorTag: String { get }
    var caseName: String { get }
    var wireCase: (label: String, words: String, values: [String]) { get }
    var underlyingErrors: [any Error] { get }
    func errorDescription(for subject: String) -> String?
    func recoverySuggestion(for subject: String) -> String?
}

extension ErrorReason {
    public var caseName: String { wireCase.label }

    public var underlyingErrors: [any Error] { [] }

    public func errorDescription(for _: String) -> String? { nil }

    public func recoverySuggestion(for _: String) -> String? { nil }

    static func formatDescription(words: String, values: [String]) -> String { values.isEmpty ? words : "\(words) \(values.joined(separator: ", "))" }

    public var formattedDescription: String {
        let (_, words, values) = wireCase
        return Self.formatDescription(words: words, values: values)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@attached(extension, conformances: ErrorReason, Equatable, Sendable, names: named(errorTag), named(caseName), named(wireCase), named(underlyingErrors)) public macro ErrorReason(tag: String? = nil) =
    #externalMacro(module: "CodingMacros", type: "ErrorReasonMacro")
