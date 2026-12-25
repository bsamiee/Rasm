public import SwiftDiagnostics
internal import SwiftParser
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct TaggedCodableMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let target = try AnnotatedEnum(declaration, annotatedBy: attribute, in: context)
        let key =
            try attribute.argument(named: "tag").map { argument throws(DiagnosticsError) in
                switch argument.as(StringLiteralExprSyntax.self)?.representedLiteralValue {
                case let literal?: literal
                case nil: throw DiagnosticsError(diagnostics: [Diagnostic(at: argument, "The tag key must be a string literal")])
                }
            } ?? "_tag"
        let isCapitalized = attribute.argument(named: "cases")?.as(MemberAccessExprSyntax.self)?.declName.baseName.text == "capitalized"
        let entries = target.cases.map { entry in (entry, tag: isCapitalized ? entry.name.prefix(1).uppercased() + entry.name.dropFirst() : entry.name) }
        let repeatedTags = entries.indices.filter { index in entries[..<index].contains { $0.tag == entries[index].tag } }.map { index in
            Diagnostic(at: entries[index].0.syntax, "Tag '\(entries[index].tag)' names more than one case")
        }
        let repeatedKeys = target.cases.flatMap { entry in
            let keys = [key] + entry.keys
            return keys.indices.filter { keys[..<$0].contains(keys[$0]) }.map { Diagnostic(at: entry.syntax, "Case '\(entry.name)' writes key '\(keys[$0])' twice") }
        }
        let name = attribute.attributeName.trimmedDescription
        let directions = [("Encodable", encodeMethod), ("Decodable", decodeInitializer)].filter { direction, _ in name.hasSuffix("TaggedCodable") || name.hasSuffix(direction) }
        let requirement = directions.map { direction, _ in "Swift::\(direction)" }.joined(separator: " & ")
        return switch repeatedTags + repeatedKeys {
        case let refused where !refused.isEmpty: throw DiagnosticsError(diagnostics: refused)
        default:
            extensionDeclaration(
                of: type, conformingTo: protocols.map { "Swift::\($0.trimmedDescription)" }, bounds: target.bounds(to: requirement),
                directions.map { _, member in target.access + member(entries, key) })
        }
    }

    private static func encodeMethod(_ entries: [(AnnotatedEnum.Case, tag: String)], key: String) -> String {
        let arms = entries.map { entry, tag in
            let writes = entry.parameters.enumerated().map { position, parameter in
                switch parameter.label {
                case let label?: "try fields.\(isOptional(parameter.type) ? "encodeIfPresent" : "encode")(\(parameter.binding), forKey: \(literal(label)))"
                case nil: "try \(parameter.binding).encode(to: encoder.payload(at: \(position), besides: \(keys(beside: entry, key: key))))"
                }
            }
            return (["case \(entry.pattern):", "try fields.encode(\(literal(tag)), forKey: \(literal(key)))"] + writes).joined(separator: "\n")
        }
        return """
            func encode(to encoder: any Swift::Encoder) throws(any Swift::Error) {
            \(entries.isEmpty ? "" : "var fields = encoder.container(keyedBy: Encoding::StringCodingKey.self)")
            switch self {
            \(arms.joined(separator: "\n"))
            }
            }
            """
    }

    private static func decodeInitializer(_ entries: [(AnnotatedEnum.Case, tag: String)], key: String) -> String {
        let arms = entries.map { entry, tag in
            let values = entry.parameters.enumerated().map { position, parameter in
                switch (parameter.label, optionalPayload(parameter.type)) {
                case (let label?, let wrapped?): "\(label): fields.decodeIfPresent((\(wrapped)).self, forKey: \(literal(label)))"
                case (let label?, nil): "\(label): fields.decode((\(parameter.type)).self, forKey: \(literal(label)))"
                case (nil, _): "(\(parameter.type))(from: decoder.payload(at: \(position), besides: \(keys(beside: entry, key: key))))"
                }
            }
            let built = ".\(entry.syntax.name.trimmed)"
            return "case \(literal(tag)): self = \(values.isEmpty ? built : "try \(built)(\(values.joined(separator: ", ")))")"
        }
        return """
            init(from decoder: any Swift::Decoder) throws(any Swift::Error) {
            let fields = try decoder.container(keyedBy: Encoding::StringCodingKey.self)
            let tag = try fields.decode(Swift::String.self, forKey: \(literal(key)))
            switch tag {
            \(arms.joined(separator: "\n"))
            default: throw Swift::DecodingError.dataCorruptedError(forKey: \(literal(key)), in: fields, debugDescription: "\\(tag) is not a valid \\(Self.self)")
            }
            }
            """
    }
}

private func literal(_ text: String) -> String { StringLiteralExprSyntax(content: text).description }

private func keys(beside entry: AnnotatedEnum.Case, key: String) -> String { "[\(([key] + entry.keys).map(literal).joined(separator: ", "))]" }

private func optionalPayload(_ type: TypeSyntax) -> TypeSyntax? {
    switch type.as(TypeSyntaxEnum.self) {
    case .optionalType(let optional): optional.wrappedType.trimmed
    case .identifierType(let named) where named.name.text == "Optional": named.genericArgumentClause?.arguments.first.flatMap { TypeSyntax($0.argument) }
    default: nil
    }
}

private func isOptional(_ type: TypeSyntax) -> Bool { optionalPayload(type) != nil }

extension AttributeSyntax { fileprivate func argument(named label: String) -> ExprSyntax? { arguments?.as(LabeledExprListSyntax.self)?.first { $0.label?.text == label }?.expression } }
