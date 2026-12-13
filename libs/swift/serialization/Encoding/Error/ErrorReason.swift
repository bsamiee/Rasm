// --- [TYPES] ---------------------------------------------------------------------------

public protocol ErrorReason: Sendable {
    static var errorTag: String { get }
    var caseName: String { get }
    var wireCase: (label: String, words: String, values: [String]) { get }
    var underlyingErrors: [any Error] { get }
    var recoverySuggestion: String? { get }
}

extension ErrorReason {
    public var caseName: String { wireCase.label }

    public var underlyingErrors: [any Error] { [] }

    public var recoverySuggestion: String? { nil }

    public var formattedDescription: String { Self.formatted(wireCase) }

    static func formatted(_ wire: (label: String, words: String, values: [String])) -> String { wire.values.isEmpty ? wire.words : "\(wire.words) \(wire.values.joined(separator: ", "))" }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@attached(extension, conformances: ErrorReason, Equatable, Sendable, names: named(errorTag), named(caseName), named(wireCase), named(underlyingErrors)) public macro ErrorReason(tag: String? = nil) =
    #externalMacro(module: "EncodingMacros", type: "ErrorReasonMacro")
