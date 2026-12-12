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
    public static var errorTag: String {
        let name = String(describing: Self.self).prefix { character in character != "<" }
        guard name == "Reason" else { return name.hasSuffix("Reason") ? "\(name.dropLast("Reason".count))Error" : "\(name)Error" }
        let qualification = String(reflecting: Self.self).split(separator: ".")
        return (qualification.count > 2 ? qualification.dropLast().last : nil).flatMap { owner in
            owner.allSatisfy { character in character.isLetter || character.isNumber || character == "_" } ? String(owner) : nil
        } ?? "ReasonError"
    }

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

@attached(extension, conformances: ErrorReason, ClassifyingReason, Equatable, Sendable, names: named(wireCase), named(underlyingErrors), named(init(classifying:))) public macro ErrorReason() =
    #externalMacro(module: "SyntaxMacros", type: "ErrorReasonMacro")
