public import SwiftDiagnostics
internal import SwiftParser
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

    var protocolType: TypeSyntax {
        switch self {
        case .encodable: "Swift::Encodable"
        case .decodable: "Swift::Decodable"
        }
    }

    func hasWitness(_ declaration: DeclSyntax) -> Bool {
        let witness: (FunctionSignatureSyntax, String, String)? =
            switch (self, declaration.as(DeclSyntaxEnum.self)) {
            case (.encodable, .functionDecl(let function))
            where function.name.text == "encode" && function.genericParameterClause == nil && !function.modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) })
                && (function.signature.returnClause.map { ["Void", "Swift.Void", "Swift::Void", "()"].contains($0.type.trimmedDescription) } ?? true):
                (function.signature, "to", "Encoder")
            case (.decodable, .initializerDecl(let initializer)) where initializer.optionalMark == nil && initializer.genericParameterClause == nil: (initializer.signature, "from", "Decoder")
            default: nil
            }
        return witness.map { signature, label, coder in
            let parameters = signature.parameterClause.parameters
            return signature.effectSpecifiers?.asyncSpecifier == nil && parameters.count == 1
                && (parameters.first.map { parameter in
                    let value = parameter.type.as(SomeOrAnyTypeSyntax.self)
                    let type = (value?.constraint ?? parameter.type).tokens(viewMode: .sourceAccurate).map(\.text).joined()
                    return parameter.firstName.text == label && value?.someOrAnySpecifier.tokenKind != .keyword(.some) && [coder, "Swift.\(coder)", "Swift::\(coder)"].contains(type)
                } ?? false)
        } ?? false
    }
}

// --- [MODELS] --------------------------------------------------------------------------

private struct TaggedField {
    let label: TokenSyntax
    let type: TypeSyntax
    let binding: TokenSyntax

    var name: String { unescape(label) }
    var key: ExprSyntax { "Encoding::StringCodingKey(stringValue: \(literal: name))" }
}

private enum TaggedMember {
    case flattened(type: TypeSyntax, binding: TokenSyntax)
    case keyed(TaggedField)

    var type: TypeSyntax {
        switch self {
        case .flattened(let type, _): type
        case .keyed(let field): field.type
        }
    }

    var binding: TokenSyntax {
        switch self {
        case .flattened(_, let binding): binding
        case .keyed(let field): field.binding
        }
    }

    var keyedField: TaggedField? {
        switch self {
        case .flattened: nil
        case .keyed(let field): field
        }
    }
}

private struct TaggedCase {
    let name: TokenSyntax
    let tag: String
    let members: [TaggedMember]

    var types: [TypeSyntax] { members.map(\.type) }
    var labeledKeys: [String] { members.compactMap(\.keyedField).map(\.name) }
}

private struct TaggedUnion {
    let annotated: AnnotatedEnum
    let nodes: [ConditionalMember<TaggedCase>]
    let key: ExprSyntax
    let fields: TokenSyntax
    let tag: TokenSyntax
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct TaggedEncodableMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] { try taggedExtensions([.encodable], for: attribute, on: declaration, of: type, conformingTo: protocols, in: context) }
}

public struct TaggedDecodableMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] { try taggedExtensions([.decodable], for: attribute, on: declaration, of: type, conformingTo: protocols, in: context) }
}

public struct TaggedCodableMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] { try taggedExtensions([.encodable, .decodable], for: attribute, on: declaration, of: type, conformingTo: protocols, in: context) }
}

private func taggedExtensions(
    _ roles: [TaggedConformance], for attribute: AttributeSyntax, on declaration: some DeclGroupSyntax, of type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
    in context: some MacroExpansionContext
) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
    let macro = "@\(attribute.attributeName.trimmedDescription)"
    let annotated = try requireAnnotatedEnum(macro: macro, declaration: declaration, in: context)
    let requested = Set(protocols.compactMap(nominalName))
    let declared = Set(annotated.declaration.inheritanceClause?.inheritedTypes.compactMap { nominalName(of: $0.type) } ?? [])
    let union = try TaggedUnion(attribute, on: annotated, macro: macro, in: context)
    let types = guaranteedTypes(in: union.nodes) { $0.types }
    return roles.compactMap { role in
        let roleNames = [role.rawValue, "Codable"]
        let conformances = requested.isDisjoint(with: roleNames) ? [] : [role.protocolType]
        let overrides = annotated.members.flatMap { $0.projecting { role.hasWitness($0) ? [$0] : [] } }
        let body =
            switch role {
            case .encodable: union.encodeMethod()
            case .decodable: union.decodeInitializer()
            }
        let witness = synthesize(body, unless: overrides)
        let requirements = declared.isDisjoint(with: roleNames) && witness != nil ? whereClause(for: types, conformingTo: role.protocolType, on: annotated) : nil
        return conformances.isEmpty && witness == nil
            ? nil : extensionDeclaration(of: type, conformingTo: conformances, whereClause: requirements) { witness.map { [MemberBlockItemSyntax(decl: $0)] } ?? [] }
    }
}

extension TaggedUnion {
    // --- [ANALYSIS]

    init(_ attribute: AttributeSyntax, on annotated: AnnotatedEnum, macro: String, in context: some MacroExpansionContext) throws(DiagnosticsError) {
        let (reserved, key, casing) = try taggingArguments(of: attribute)
        let cases = annotated.cases
        let collisions = collisionDiagnostics(
            in: cases, keyedBy: { casing.tag(for: unescape($0.name)) },
            diagnose: { entry, tag in Diagnostic(node: entry.name, message: MacroExpansionErrorMessage("Tag '\(tag)' names more than one case")) })
        let diagnostics =
            collisions
            + cases.flatMap(\.values).flatMap { entry in
                let parameters = entry.parameterClause?.parameters ?? []
                return parameters.enumerated().compactMap { index, parameter -> Diagnostic? in
                    let label = fieldLabel(parameter)
                    let message: String? =
                        switch (label.map(unescape), parameter.type.as(ImplicitlyUnwrappedOptionalTypeSyntax.self)) {
                        case (_, .some): "Implicitly unwrapped optionals are not supported; write 'T?' or 'Optional<T>' directly"
                        case (let key?, nil) where key == reserved: "\"\(reserved)\" is reserved by \(macro) for the case discriminant"
                        case (let key?, nil) where parameters.prefix(index).compactMap(fieldLabel).map(unescape).contains(key): "Duplicate coding key '\(key)' in case '\(unescape(entry.name))'"
                        default: nil
                        }
                    return message.map { Diagnostic(node: label.map(Syntax.init) ?? Syntax(parameter.type), message: MacroExpansionErrorMessage($0)) }
                }
            }
        try validate(diagnostics, in: context)

        let nodes = cases.flatMap { node in
            node.projecting { element in
                let parameters = element.parameterClause?.parameters ?? []
                let members: [TaggedMember] = parameters.map { parameter in
                    switch fieldLabel(parameter) {
                    case let label?: .keyed(TaggedField(label: label, type: parameter.type, binding: context.makeUniqueName(unescape(label))))
                    case nil: .flattened(type: parameter.type, binding: context.makeUniqueName("payload"))
                    }
                }
                return [TaggedCase(name: element.name, tag: casing.tag(for: unescape(element.name)), members: members)]
            }
        }
        self.init(annotated: annotated, nodes: nodes, key: key, fields: context.makeUniqueName("fields"), tag: context.makeUniqueName("tag"))
    }

    // --- [BODIES]

    func encodeMethod() -> DeclSyntax {
        let hasUnconditionalCase = nodes.contains { $0.unconditional != nil }
        let container: CodeBlockItemSyntax = "var \(fields) = encoder.container(keyedBy: Encoding::StringCodingKey.self)"
        let methodSetup = hasUnconditionalCase ? [container] : []
        let branchSetup = hasUnconditionalCase ? [] : [container]
        let cases = buildSwitchCases(in: nodes) { entry in
            let labeled = entry.labeledKeys
            let writes: [CodeBlockItemSyntax] = entry.members.map { member in
                switch member {
                case .keyed(let field): "try \(fields).encodeField(\(field.binding), forKey: \(field.key))"
                case .flattened(_, let binding):
                    labeled.isEmpty
                        ? "try encoder.encodeTaggedPayload(\(binding), tag: \(key))"
                        : "try encoder.encodeTaggedPayload(\(binding), tag: \(key), excluding: \(literal: labeled))"
                }
            }
            let pattern = enumCasePattern(entry.name, binding: entry.members.map { PatternSyntax(IdentifierPatternSyntax(identifier: $0.binding)) })
            return switchCase(pattern) {
                branchSetup
                ExprSyntax("try \(fields).encodeField(\(literal: entry.tag) as Swift::String, forKey: \(key))")
                writes
            }
        }
        let body = CodeBlockItemListSyntax {
            methodSetup
            switchExpression(ExprSyntax("self"), cases: cases)
        }
        return "\(annotated.access) func encode(to encoder: any Swift::Encoder) throws(Swift::EncodingError) { \(body) }"
    }

    func decodeInitializer() -> DeclSyntax {
        let cases = buildSwitchCases(in: nodes) { entry in
            let labeled = entry.labeledKeys
            let values: [LabeledExprSyntax] = entry.members.map { member in
                switch member {
                case .keyed(let field):
                    LabeledExprSyntax(label: field.label.trimmed, colon: .colonToken(), expression: ExprSyntax("try \(fields).decodeField(forKey: \(field.key), as: (\(field.type.trimmed)).self)"))
                case .flattened(let type, _):
                    LabeledExprSyntax(
                        expression: labeled.isEmpty
                            ? ExprSyntax("try decoder.decodeTaggedPayload((\(type.trimmed)).self, tag: \(key))")
                            : ExprSyntax("try decoder.decodeTaggedPayload((\(type.trimmed)).self, tag: \(key), excluding: \(literal: labeled))"))
                }
            }
            return switchCase(ExpressionPatternSyntax(expression: ExprSyntax(literal: entry.tag))) {
                InfixOperatorExprSyntax(leftOperand: ExprSyntax("self"), operator: AssignmentExprSyntax(), rightOperand: enumCaseExpression(entry.name, arguments: LabeledExprListSyntax { values }))
            }
        }
        let refusal: SwitchCaseSyntax = """
            default:
                throw Swift::DecodingError.dataCorruptedError(forKey: \(key), in: \(fields), debugDescription: "\\(\(tag)) is not a valid \\(Self.self)")
            """
        let body = CodeBlockItemListSyntax {
            DeclSyntax("let \(fields) = try Swift::DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: Encoding::StringCodingKey.self) }")
            DeclSyntax("let \(tag) = try \(fields).decodeField(forKey: \(key), as: Swift::String.self)")
            switchExpression(
                DeclReferenceExprSyntax(baseName: tag),
                cases: SwitchCaseListSyntax {
                    cases
                    refusal
                })
        }
        return "\(annotated.access) init(from decoder: any Swift::Decoder) throws(Swift::DecodingError) { \(body) }"
    }
}

private func taggingArguments(of attribute: AttributeSyntax) throws(DiagnosticsError) -> (reserved: String, key: ExprSyntax, casing: TagCasing) {
    let (reserved, key): (String, ExprSyntax) =
        switch attribute.argument(named: "tag") {
        case nil: ("_tag", "Encoding::StringCodingKey.tag")
        case let argument? where namedMember(argument, of: "StringCodingKey") == "tag": ("_tag", "Encoding::StringCodingKey.tag")
        case let argument?:
            switch argument.as(StringLiteralExprSyntax.self)?.representedLiteralValue {
            case let literal?: (literal, "Encoding::StringCodingKey(stringValue: \(literal: literal))")
            case nil: throw DiagnosticsError(refusing: argument, "The tag key must be a string literal or .tag")
            }
        }
    let casing: TagCasing =
        switch attribute.argument(named: "cases") {
        case nil: .declared
        case let expression?:
            switch namedMember(expression, of: "TagCasing").flatMap(TagCasing.init(rawValue:)) {
            case let value?: value
            case nil: throw DiagnosticsError(refusing: expression, "The casing of cases must name a case of TagCasing")
            }
        }
    return (reserved, key, casing)
}

private func namedMember(_ expression: ExprSyntax, of type: String) -> String? {
    expression.as(MemberAccessExprSyntax.self).flatMap { access in
        let base = access.base?.tokens(viewMode: .sourceAccurate).map(\.text).joined()
        return access.declName.argumentNames == nil && (base.map { [type, "Encoding.\(type)", "Encoding::\(type)"].contains($0) } ?? true) ? unescape(access.declName.baseName) : nil
    }
}

private func fieldLabel(_ parameter: EnumCaseParameterSyntax) -> TokenSyntax? { parameter.firstName.flatMap { $0.tokenKind == .wildcard ? nil : $0 } }
