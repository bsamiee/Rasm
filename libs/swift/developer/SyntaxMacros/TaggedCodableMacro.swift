internal import SwiftDiagnostics
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [MODELS] --------------------------------------------------------------------------

private struct TaggedField {
    let wireKey: String
    let binding: String
    let argumentLabel: String
    let type: TypeSyntax
}

private enum TaggedPayload {
    case empty
    case unlabeled(TypeSyntax)
    case labeled([TaggedField])
}

private struct TaggedCase {
    let pattern: String
    let wireTag: String
    let payload: TaggedPayload
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct TaggedEncodableMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of _: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext,
    ) throws -> [ExtensionDeclSyntax] {
        let analyzed = try analyzeCases(macro: "@TaggedEncodable", declaration: declaration, in: context)
        let usedGenerics = usedGenericParameters(in: payloadTypes(in: analyzed.nodes), declared: analyzed.enumInfo.genericNames)
        let constraint = whereClause(for: usedGenerics, conformances: ["Swift::Encodable"])
        return [
            try extensionDeclaration(
                of: type,
                conformingTo: protocols,
                whereClause: constraint,
                body: encodeMethodBody(analyzed: analyzed, in: context),
            )
        ]
    }
}

public struct TaggedDecodableMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of _: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext,
    ) throws -> [ExtensionDeclSyntax] {
        let analyzed = try analyzeCases(macro: "@TaggedDecodable", declaration: declaration, in: context)
        let usedGenerics = usedGenericParameters(in: payloadTypes(in: analyzed.nodes), declared: analyzed.enumInfo.genericNames)
        let constraint = whereClause(for: usedGenerics, conformances: ["Swift::Decodable"])
        return [
            try extensionDeclaration(
                of: type,
                conformingTo: protocols,
                whereClause: constraint,
                body: decodeInitializerBody(analyzed: analyzed, in: context),
            )
        ]
    }
}

public struct TaggedCodableMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of _: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext,
    ) throws -> [ExtensionDeclSyntax] {
        let analyzed = try analyzeCases(macro: "@TaggedCodable", declaration: declaration, in: context)
        let encodeBody = encodeMethodBody(analyzed: analyzed, in: context)
        let decodeBody = decodeInitializerBody(analyzed: analyzed, in: context)
        let usedGenerics = usedGenericParameters(in: payloadTypes(in: analyzed.nodes), declared: analyzed.enumInfo.genericNames)
        guard !usedGenerics.isEmpty else {
            return [
                try extensionDeclaration(
                    of: type,
                    conformingTo: protocols,
                    whereClause: "",
                    body: """
                        \(encodeBody)
                        \(decodeBody)
                        """,
                )
            ]
        }
        let encodeProtocols: [TypeSyntax] = wantsConformance(protocols, matching: ["Codable", "Swift.Codable", "Encodable", "Swift.Encodable"]) ? ["Swift::Encodable"] : []
        let decodeProtocols: [TypeSyntax] = wantsConformance(protocols, matching: ["Codable", "Swift.Codable", "Decodable", "Swift.Decodable"]) ? ["Swift::Decodable"] : []
        return [
            try extensionDeclaration(
                of: type,
                conformingTo: encodeProtocols,
                whereClause: whereClause(for: usedGenerics, conformances: ["Swift::Encodable"]),
                body: encodeBody,
            ),
            try extensionDeclaration(
                of: type,
                conformingTo: decodeProtocols,
                whereClause: whereClause(for: usedGenerics, conformances: ["Swift::Decodable"]),
                body: decodeBody,
            ),
        ]
    }
}

private func wantsConformance(_ protocols: [TypeSyntax], matching names: Set<String>) -> Bool {
    protocols.contains { proto in names.contains(proto.trimmedDescription) }
}

private func encodeMethodBody(
    analyzed: (enumInfo: AnnotatedEnum, nodes: [EnumMemberNode<TaggedCase>]),
    in context: some MacroExpansionContext,
) -> String {
    let fieldsVar = context.makeUniqueName("fields")
    let payloadVar = context.makeUniqueName("payload")
    let body = switchExpression(
        subject: ExprSyntax("self"),
        cases: buildSwitchCases(in: analyzed.nodes) { entry in encodeSwitchCase(for: entry, fieldsVar: fieldsVar, payloadVar: payloadVar) },
    )
    return """
            \(analyzed.enumInfo.acl)func encode(to encoder: any Swift::Encoder) throws {
                \(body)
            }
        """
}

private func decodeInitializerBody(
    analyzed: (enumInfo: AnnotatedEnum, nodes: [EnumMemberNode<TaggedCase>]),
    in context: some MacroExpansionContext,
) -> String {
    let fieldsVar = context.makeUniqueName("fields")
    let tagVar = context.makeUniqueName("tag")
    let defaultArm = SwitchCaseSyntax(
        """
        default:
            throw Swift::DecodingError.dataCorruptedError(forKey: Encoding::TaggedCodingKey.tag, in: \(fieldsVar), debugDescription: "\\(\(tagVar)) is not a valid \\(Self.self)")
        """
    )
    let caseList = buildSwitchCases(in: analyzed.nodes) { entry in decodeSwitchCase(for: entry, fieldsVar: fieldsVar) }
    let switchExpr = switchExpression(
        subject: ExprSyntax("\(tagVar)"),
        cases: SwitchCaseListSyntax(Array(caseList) + [.switchCase(defaultArm.with(\.trailingTrivia, .newline))]),
    )
    return """
            \(analyzed.enumInfo.acl)init(from decoder: any Swift::Decoder) throws {
                let \(fieldsVar) = try decoder.container(keyedBy: Encoding::TaggedCodingKey.self)
                let \(tagVar) = try \(fieldsVar).decode(Swift::String.self, forKey: Encoding::TaggedCodingKey.tag)
                \(switchExpr)
            }
        """
}

private func analyzeCases(
    macro: String,
    declaration: some DeclGroupSyntax,
    in context: some MacroExpansionContext,
) throws -> (enumInfo: AnnotatedEnum, nodes: [EnumMemberNode<TaggedCase>]) {
    let enumInfo = try requireAnnotatedEnum(macro: macro, declaration: declaration, in: context)
    let collected = collectEnumMembers(in: enumInfo.enumDecl.memberBlock.members, macro: macro) { element in
        parseCase(element, macro: macro, in: context)
    }
    guard collected.diagnostics.isEmpty else { throw DiagnosticsError(diagnostics: collected.diagnostics) }
    return (enumInfo, collected.nodes)
}

private func parseCase(
    _ element: EnumCaseElementSyntax,
    macro: String,
    in context: some MacroExpansionContext,
) -> (case: TaggedCase?, diagnostics: [Diagnostic]) {
    let rawName = unescape(element.name)
    let pattern = element.name.trimmedDescription
    guard let parameters = element.parameterClause?.parameters, !parameters.isEmpty else {
        return (TaggedCase(pattern: pattern, wireTag: rawName, payload: .empty), [])
    }
    if parameters.count == 1, let only = parameters.first, only.firstName == nil || only.firstName?.tokenKind == .wildcard {
        return switch invalidUnlabeledDiagnostic(only.type, macro: macro) {
            case let message?: (nil, [Diagnostic(node: only.type, message: message)])
            case nil: (TaggedCase(pattern: pattern, wireTag: rawName, payload: .unlabeled(only.type)), [])
        }
    }
    let perParameter = parameters.map { parameter -> (field: TaggedField?, diagnostics: [Diagnostic]) in
        let iuoDiagnostics: [Diagnostic] =
            switch parameter.type.as(TypeSyntaxEnum.self) {
                case .implicitlyUnwrappedOptionalType:
                    [Diagnostic(node: parameter.type, message: MacroExpansionErrorMessage("Implicitly unwrapped optionals are not supported; write 'T?' or 'Optional<T>' directly"))]
                default: []
            }
        guard let firstName = parameter.firstName, firstName.tokenKind != .wildcard else {
            return (nil, iuoDiagnostics + [Diagnostic(node: parameter, message: MacroExpansionErrorMessage("\(macro) requires all associated values to be labeled when flattening multiple fields"))])
        }
        let wireKey = unescape(firstName)
        return switch wireKey {
            case "_tag":
                (nil, iuoDiagnostics + [Diagnostic(node: firstName, message: MacroExpansionErrorMessage("\"_tag\" is reserved by \(macro) for the case discriminant"))])
            default:
                (
                    TaggedField(
                        wireKey: wireKey,
                        binding: context.makeUniqueName(wireKey).trimmedDescription,
                        argumentLabel: "\(firstName.trimmedDescription): ",
                        type: parameter.type,
                    ),
                    iuoDiagnostics,
                )
        }
    }
    let duplicateDiagnostics = perParameter.compactMap(\.field).reduce(into: (seen: Set<String>(), diagnostics: [Diagnostic]())) { state, field in
        if !state.seen.insert(field.wireKey).inserted {
            state.diagnostics.append(Diagnostic(node: element, message: MacroExpansionErrorMessage("Duplicate coding key '\(field.wireKey)' in case '\(rawName)'")))
        }
    }.diagnostics
    let diagnostics = perParameter.flatMap(\.diagnostics) + duplicateDiagnostics
    return diagnostics.isEmpty
        ? (TaggedCase(pattern: pattern, wireTag: rawName, payload: .labeled(perParameter.compactMap(\.field))), [])
        : (nil, diagnostics)
}

private func encodeSwitchCase(for entry: TaggedCase, fieldsVar: TokenSyntax, payloadVar: TokenSyntax) -> SwitchCaseSyntax {
    switch entry.payload {
        case .empty:
            SwitchCaseSyntax(
                """
                case .\(raw: entry.pattern):
                    var \(fieldsVar) = encoder.container(keyedBy: Encoding::TaggedCodingKey.self)
                    try \(fieldsVar).encode(\(literal: entry.wireTag), forKey: Encoding::TaggedCodingKey.tag)
                """
            )
        case .unlabeled:
            SwitchCaseSyntax(
                """
                case .\(raw: entry.pattern)(let \(payloadVar)):
                    var \(fieldsVar) = encoder.container(keyedBy: Encoding::TaggedCodingKey.self)
                    try \(fieldsVar).encode(\(literal: entry.wireTag), forKey: Encoding::TaggedCodingKey.tag)
                    try encoder.encodeTaggedPayload(\(payloadVar))
                """
            )
        case .labeled(let fields):
            encodeLabeledSwitchCase(pattern: entry.pattern, wireTag: entry.wireTag, fields: fields, fieldsVar: fieldsVar)
    }
}

private func encodeLabeledSwitchCase(pattern: String, wireTag: String, fields: [TaggedField], fieldsVar: TokenSyntax) -> SwitchCaseSyntax {
    let bindings = fields.map { field in "let \(field.binding)" }.joined(separator: ", ")
    let encodes = fields.map { field in
        "try \(fieldsVar).encodeField(\(field.binding), forKey: Encoding::TaggedCodingKey(\(ExprSyntax(literal: field.wireKey))))"
    }
    .joined(separator: "\n    ")
    return SwitchCaseSyntax(
        """
        case .\(raw: pattern)(\(raw: bindings)):
            var \(fieldsVar) = encoder.container(keyedBy: Encoding::TaggedCodingKey.self)
            try \(fieldsVar).encode(\(literal: wireTag), forKey: Encoding::TaggedCodingKey.tag)
            \(raw: encodes)
        """
    )
}

private func decodeSwitchCase(for entry: TaggedCase, fieldsVar: TokenSyntax) -> SwitchCaseSyntax {
    switch entry.payload {
        case .empty:
            SwitchCaseSyntax("case \(literal: entry.wireTag): self = .\(raw: entry.pattern)")
        case .unlabeled(let payloadType):
            SwitchCaseSyntax("case \(literal: entry.wireTag): self = try .\(raw: entry.pattern)(decoder.decodeTaggedPayload(\(raw: typeMetatypeTarget(payloadType)).self))")
        case .labeled(let fields):
            decodeLabeledSwitchCase(pattern: entry.pattern, wireTag: entry.wireTag, fields: fields, fieldsVar: fieldsVar)
    }
}

private func decodeLabeledSwitchCase(pattern: String, wireTag: String, fields: [TaggedField], fieldsVar: TokenSyntax) -> SwitchCaseSyntax {
    let decodes = fields.map { field in
        "\(field.argumentLabel)\(fieldsVar).decodeField(forKey: Encoding::TaggedCodingKey(\(ExprSyntax(literal: field.wireKey))), as: \(typeMetatypeTarget(field.type)).self)"
    }
    .joined(separator: ",\n        ")
    return SwitchCaseSyntax(
        """
        case \(literal: wireTag):
            self = try .\(raw: pattern)(
                \(raw: decodes)
            )
        """
    )
}

private func payloadTypes(in nodes: [EnumMemberNode<TaggedCase>]) -> [TypeSyntax] {
    nodes.allCases().flatMap { entry -> [TypeSyntax] in
        switch entry.payload {
            case .empty: []
            case .unlabeled(let type): [type]
            case .labeled(let fields): fields.map(\.type)
        }
    }
}

private func typeMetatypeTarget(_ type: TypeSyntax) -> String {
    let trimmed = type.trimmedDescription
    return switch type.as(TypeSyntaxEnum.self) {
        case .optionalType, .someOrAnyType, .compositionType, .functionType, .attributedType:
            "(\(trimmed))"
        default:
            trimmed
    }
}

private func invalidUnlabeledDiagnostic(_ type: TypeSyntax, macro: String) -> MacroExpansionErrorMessage? {
    switch type.as(TypeSyntaxEnum.self) {
        case .implicitlyUnwrappedOptionalType:
            MacroExpansionErrorMessage("Implicitly unwrapped optionals are not supported; write 'T?' or 'Optional<T>' directly")
        case .optionalType, .arrayType, .dictionaryType, .tupleType, .functionType, .someOrAnyType, .compositionType:
            MacroExpansionErrorMessage("\(macro) unlabeled single payload must be a non-optional, non-collection nominal type")
        default:
            nil
    }
}
