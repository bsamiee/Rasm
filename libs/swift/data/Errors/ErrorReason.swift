// --- [TYPES] ---------------------------------------------------------------------------

public protocol ErrorReason: Equatable {
    var wireCase: (label: String, words: String, values: [String]) { get }
    var underlyingErrors: [any Error] { get }
}

extension ErrorReason {
    public var underlyingErrors: [any Error] { [] }

    static func formatDescription(words: String, values: [String]) -> String {
        values.isEmpty ? words : "\(words) \(values.joined(separator: ", "))"
    }

    var formattedDescription: String {
        let (_, words, values) = wireCase
        return Self.formatDescription(words: words, values: values)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@attached(extension, conformances: ErrorReason, Equatable, Sendable, names: named(wireCase), named(underlyingErrors))
public macro ErrorReason() = #externalMacro(module: "ErrorsMacros", type: "ErrorReasonMacro")
