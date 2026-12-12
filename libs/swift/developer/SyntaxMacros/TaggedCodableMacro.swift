internal import SwiftDiagnostics
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

private enum TagCasing: String {
    case declared
    case capitalized

    func tag(for name: String) -> String {
        switch self {
        case .declared: name
        case .capitalized: name.prefix(1).uppercased() + name.dropFirst()
        }
    }
}

private enum TaggedConformance: String {
    case encodable = "Encodable"
    case decodable = "Decodable"
}

// --- [MODELS] --------------------------------------------------------------------------

private struct TaggedValue {
    let label: TokenSyntax?
    let binding: TokenSyntax
    let type: TypeSyntax
}

private struct TaggedCase {
    let name: TokenSyntax
    let tag: String
    let values: [TaggedValue]
}

private struct TaggedUnion {
    let annotated: AnnotatedEnum
    let nodes: [EnumMemberNode<TaggedCase>]
    let key: ExprSyntax
    let fields: TokenSyntax
    let tag: TokenSyntax
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct TaggedEncodableMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] { try taggedExtensions([.encodable], for: attribute, on: declaration, of: type, conformingTo: protocols, in: context) }
}

public struct TaggedDecodableMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] { try taggedExtensions([.decodable], for: attribute, on: declaration, of: type, conformingTo: protocols, in: context) }
}

public struct TaggedCodableMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] { try taggedExtensions([.encodable, .decodable], for: attribute, on: declaration, of: type, conformingTo: protocols, in: context) }
}

private func taggedExtensions(
    _ conformances: [TaggedConformance], for attribute: AttributeSyntax, on declaration: some DeclGroupSyntax, of type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
    in context: some MacroExpansionContext
) throws -> [ExtensionDeclSyntax] {
    let union = try TaggedUnion(attribute, on: declaration, in: context)
    let generics = usedGenericParameters(in: union.nodes.allCases().flatMap(\.values).map(\.type), declared: union.annotated.genericNames)
    let requested = Set(protocols.compactMap(nominalName))
    return try conformances.map { conformance in
        let name = "Swift::\(conformance.rawValue)"
        let body =
            switch conformance {
            case .encodable: union.encodeMethod
            case .decodable: union.decodeInitializer
            }
        return try extensionDeclaration(
            of: type, conformingTo: requested.isDisjoint(with: [conformance.rawValue, "Codable"]) ? [] : [TypeSyntax("\(raw: name)")], whereClause: whereClause(for: generics, conformances: [name]),
            body: body)
    }
}

extension TaggedUnion {
    // --- [ANALYSIS]

    init(_ attribute: AttributeSyntax, on declaration: some DeclGroupSyntax, in context: some MacroExpansionContext) throws {
        let macro = "@\(attribute.attributeName.trimmedDescription)"
        let annotated = try requireAnnotatedEnum(macro: macro, declaration: declaration, in: context)
        let (reserved, key, casing) = try taggingArguments(of: attribute)
        let collected = collectEnumMembers(in: annotated.enumDecl.memberBlock.members, macro: macro) { element in parseCase(element, macro: macro, reserving: reserved, casing: casing, in: context) }
        let colliding = Dictionary(grouping: collected.nodes.allCases(), by: \.tag).values.compactMap { cases in cases.first { entry in unescape(entry.name) != unescape(cases[0].name) } }
        let diagnostics = collected.diagnostics + colliding.map { entry in Diagnostic(node: entry.name, message: MacroExpansionErrorMessage("Tag '\(entry.tag)' names more than one case")) }
        guard diagnostics.isEmpty else { throw DiagnosticsError(diagnostics: diagnostics) }
        self.init(annotated: annotated, nodes: collected.nodes, key: key, fields: context.makeUniqueName("fields"), tag: context.makeUniqueName("tag"))
    }

    // --- [BODIES]

    var encodeMethod: String {
        let cases = buildSwitchCases(in: nodes) { entry in
            let bindings = entry.values.map { value in "let \(value.binding)" }
            let writes = entry.values.map { value in
                switch value.label {
                case let label?: "try \(fields).encodeField(\(value.binding), forKey: \(codingKey(for: label)))"
                case nil: "try encoder.encodeTaggedPayload(\(value.binding), tag: \(key))"
                }
            }
            return SwitchCaseSyntax(
                """
                case .\(entry.name.trimmed)\(raw: argumentClause(bindings)):
                    var \(fields) = encoder.container(keyedBy: Encoding::StringCodingKey.self)
                    try \(fields).encode(\(literal: entry.tag), forKey: \(key))
                    \(raw: writes.joined(separator: "\n    "))
                """)
        }
        return """
                \(annotated.acl)func encode(to encoder: any Swift::Encoder) throws {
                    \(switchExpression(subject: "self", cases: cases))
                }
            """
    }

    var decodeInitializer: String {
        let cases = buildSwitchCases(in: nodes) { entry in
            let arguments = entry.values.map { value in
                switch value.label {
                case let label?: "\(label.trimmed): try \(fields).decodeField(forKey: \(codingKey(for: label)), as: \(metatype(of: value.type)))"
                case nil: "try decoder.decodeTaggedPayload(\(metatype(of: value.type)), tag: \(key))"
                }
            }
            return SwitchCaseSyntax("case \(literal: entry.tag): self = .\(entry.name.trimmed)\(raw: argumentClause(arguments))")
        }
        let refusal = SwitchCaseSyntax(
            """
            default:
                throw Swift::DecodingError.dataCorruptedError(forKey: \(key), in: \(fields), debugDescription: "\\(\(tag)) is not a valid \\(Self.self)")
            """)
        return """
                \(annotated.acl)init(from decoder: any Swift::Decoder) throws {
                    let \(fields) = try decoder.container(keyedBy: Encoding::StringCodingKey.self)
                    let \(tag) = try \(fields).decode(Swift::String.self, forKey: \(key))
                    \(switchExpression(subject: ExprSyntax("\(tag)"), cases: SwitchCaseListSyntax(Array(cases) + [.switchCase(refusal)])))
                }
            """
    }
}

private func taggingArguments(of attribute: AttributeSyntax) throws -> (reserved: String, key: ExprSyntax, casing: TagCasing) {
    let arguments: LabeledExprListSyntax =
        switch attribute.arguments {
        case .argumentList(let list): list
        default: []
        }
    func argument(_ label: String) -> ExprSyntax? { arguments.first { argument in argument.label?.text == label }?.expression }
    let tag = argument("tag")
    let segments = tag?.as(StringLiteralExprSyntax.self).map { literal in Array(literal.segments) }
    let (reserved, key): (String, ExprSyntax) =
        switch (tag, segments?.first, segments?.count) {
        case (nil, _, _): ("_tag", "Encoding::StringCodingKey.tag")
        case (let literal?, .stringSegment(let segment), 1): (segment.content.text, "Encoding::StringCodingKey(stringValue: \(literal.trimmed))")
        case (let other?, _, _): throw DiagnosticsError(diagnostics: [Diagnostic(node: other, message: MacroExpansionErrorMessage("The tag key must be a string literal"))])
        }
    let casing: TagCasing =
        switch argument("cases") {
        case nil: .declared
        case let expression?:
            switch expression.as(MemberAccessExprSyntax.self).flatMap({ access in TagCasing(rawValue: access.declName.baseName.text) }) {
            case let named?: named
            case nil: throw DiagnosticsError(diagnostics: [Diagnostic(node: expression, message: MacroExpansionErrorMessage("The casing of cases must name a case of TagCasing"))])
            }
        }
    return (reserved, key, casing)
}

private func parseCase(
    _ element: EnumCaseElementSyntax, macro: String, reserving reserved: String, casing: TagCasing, in context: some MacroExpansionContext
) -> (case: TaggedCase?, diagnostics: [Diagnostic]) {
    let name = unescape(element.name)
    let values = (element.parameterClause?.parameters ?? []).map { parameter in
        let label = parameter.firstName.flatMap { token in token.tokenKind == .wildcard ? nil : token }
        return TaggedValue(label: label, binding: context.makeUniqueName(label.map(unescape) ?? "payload"), type: parameter.type)
    }
    let labels = values.compactMap(\.label).map(unescape)
    let refusals: [Diagnostic] = values.flatMap { value -> [(node: Syntax, message: String)] in
        let optional: [(node: Syntax, message: String)] =
            value.type.is(ImplicitlyUnwrappedOptionalTypeSyntax.self) ? [(Syntax(value.type), "Implicitly unwrapped optionals are not supported; write 'T?' or 'Optional<T>' directly")] : []
        let label: [(node: Syntax, message: String)] =
            switch (value.label, value.type.as(TypeSyntaxEnum.self)) {
            case (let label?, _) where unescape(label) == reserved: [(Syntax(label), "\"\(reserved)\" is reserved by \(macro) for the case discriminant")]
            case (_?, _): []
            case (nil, _) where element.unlabeledPayload == nil: [(Syntax(value.type), "\(macro) requires all associated values to be labeled when flattening multiple fields")]
            case (nil, .optionalType), (nil, .arrayType), (nil, .dictionaryType), (nil, .tupleType), (nil, .functionType), (nil, .someOrAnyType), (nil, .compositionType):
                [(Syntax(value.type), "\(macro) unlabeled single payload must be a non-optional, non-collection nominal type")]
            case (nil, _): []
            }
        return optional + label
    }.map { refusal in Diagnostic(node: refusal.node, message: MacroExpansionErrorMessage(refusal.message)) }
    let repeated = labels.enumerated().filter { offset, label in label != reserved && labels.prefix(offset).contains(label) }.map { _, label in
        Diagnostic(node: element, message: MacroExpansionErrorMessage("Duplicate coding key '\(label)' in case '\(name)'"))
    }
    return (TaggedCase(name: element.name, tag: casing.tag(for: name), values: values), refusals + repeated)
}

private func codingKey(for label: TokenSyntax) -> String { "Encoding::StringCodingKey(stringValue: \(ExprSyntax(literal: unescape(label))))" }

private func argumentClause(_ arguments: [String]) -> String { arguments.isEmpty ? "" : "(\(arguments.joined(separator: ", ")))" }

private func metatype(of type: TypeSyntax) -> String {
    switch type.as(TypeSyntaxEnum.self) {
    case .optionalType, .someOrAnyType, .compositionType, .functionType, .attributedType: "(\(type.trimmed)).self"
    default: "\(type.trimmed).self"
    }
}
