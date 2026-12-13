public import SwiftDiagnostics
internal import SwiftParser
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct DomainErrorMacro: MemberMacro, MemberAttributeMacro, ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax, conformingTo _: [TypeSyntax], in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [DeclSyntax] { try errorStorageMembers(macro: "@DomainError", of: attribute, on: declaration, in: context) }

    public static func expansion(
        of attribute: AttributeSyntax, attachedTo _: some DeclGroupSyntax, providingAttributesFor member: some DeclSyntaxProtocol, in _: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [AttributeSyntax] {
        switch (statusCodeArgument(of: attribute), member.as(EnumDeclSyntax.self)) {
        case (.none, let reasonEnum?) where unescape(reasonEnum.name) == "Reason":
            let existing = reasonEnum.attributes.compactMap { $0.as(AttributeSyntax.self) }.first { nominalName(of: $0.attributeName) == "ErrorReason" }
            let explicitTag = attribute.argument(named: "tag")
            return switch (existing, explicitTag) {
            case (.some, .some(let tag)) where !tag.is(NilLiteralExprSyntax.self): throw DiagnosticsError(refusing: attribute, "Specify the error tag in @DomainError or @ErrorReason, not both")
            case (.some, _): []
            case (nil, let tag?) where !tag.is(NilLiteralExprSyntax.self): ["@ErrorReason(tag: \(tag.trimmed))"]
            case (nil, _): ["@ErrorReason"]
            }
        default: return []
        }
    }

    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        switch (declaration.as(StructDeclSyntax.self), statusCodeArgument(of: attribute)) {
        case (nil, _): []
        case (.some, .some): protocols.contains { nominalName(of: $0) == "StatusCode" } ? [extensionDeclaration(of: type, conformingTo: ["Encoding::StatusCode"]) {}] : []
        case (let target?, nil): try domainConformance(on: target, of: type, conformingTo: protocols, in: context)
        }
    }

    private static func domainConformance(
        on declaration: StructDeclSyntax, of type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let regions = try configuredRegions(in: declaration.memberBlock.members, context: context)
        let members = conditionalMembers(in: declaration.memberBlock.members, configured: regions)
        let classifies = members.flatMap(\.values).compactMap { $0.as(FunctionDeclSyntax.self) }.contains { function in
            let parameters = function.signature.parameterClause.parameters
            return unescape(function.name) == "reason" && function.modifiers.contains { $0.name.tokenKind == .keyword(.static) } && parameters.count == 1
                && parameters.first?.firstName.text == "classifying"
        }
        let conformance: [TypeSyntax] = protocols.compactMap { protocolType in
            switch nominalName(of: protocolType) {
            case "Error": "Swift::Error"
            case "DomainError": "Encoding::DomainError"
            case "ClassifyingError" where classifies: "Encoding::ClassifyingError"
            default: nil
            }
        }
        return conformance.isEmpty ? [] : [extensionDeclaration(of: type, conformingTo: conformance) {}]
    }
}

public struct ErrorStorageMacro: MemberMacro, Sendable {
    /// Emits Foundation witnesses on the concrete type, as clients importing only its declaring module otherwise select Foundation's default implementations
    public static func expansion(
        of attribute: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax, conformingTo _: [TypeSyntax], in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [DeclSyntax] { try errorStorageMembers(macro: "@ErrorStorage", of: attribute, on: declaration, in: context) }
}

public struct ErrorReasonMacro: ExtensionMacro, Sendable {
    // --- [EXPANSION]

    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let analysis = try requireAnnotatedEnum(macro: "@ErrorReason", declaration: declaration, in: context)
        let nodes = analysis.cases
        try validate(
            collisionDiagnostics(
                in: nodes, keyedBy: { unescape($0.name) },
                diagnose: { entry, name in Diagnostic(node: entry.name, message: MacroExpansionErrorMessage("Duplicate or overloaded case '\(name)' is not supported by @ErrorReason")) }), in: context)

        let overrides = analysis.members.flatMap { node in
            node.projecting { member -> [PatternBindingSyntax] in
                switch member.as(VariableDeclSyntax.self) {
                case let variable? where variable.modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) }):
                    variable.bindings.filter { $0.pattern.as(IdentifierPatternSyntax.self).map { unescape($0.identifier) } == "errorTag" }
                default: []
                }
            }
        }
        let tag: String =
            switch (try explicitTag(in: attribute), overrides.first) {
            case (.some, .some): throw DiagnosticsError(refusing: attribute, "Specify the error tag in @ErrorReason or with a static errorTag witness")
            case (let tag?, nil): tag
            case (nil, _): defaultTag(of: analysis)
            }
        let tagWitness = synthesize("\(analysis.access) static var errorTag: Swift::String { \(literal: tag) }", unless: overrides)

        let boundCases = nodes.flatMap { node in
            node.projecting { entry -> [(label: String, pattern: PatternSyntax, leaves: [TokenSyntax])] in
                let (pattern, leaves) = bindCase(entry, in: context)
                return [(unescape(entry.name), pattern, leaves)]
            }
        }
        let labels = buildSwitchCases(in: nodes) { entry in switchCase(enumCasePattern(entry.name, binding: [])) { ExprSyntax(literal: unescape(entry.name)) } }
        let wire = buildSwitchCases(in: boundCases) { entry in
            let values = ArrayExprSyntax { entry.leaves.map { ArrayElementSyntax(expression: ExprSyntax("Encoding::formatErrorFact(\($0))")) } }
            let facts = entry.leaves.isEmpty ? ExprSyntax("[]") : ExprSyntax("\(values).compactMap(\\.self)")
            return switchCase(entry.pattern) { ExprSyntax("(\(literal: entry.label), \(literal: camelToWords(entry.label)), \(facts))") }
        }
        let underlying = buildSwitchCases(in: boundCases) { entry in
            switchCase(entry.pattern) {
                let calls = entry.leaves.map { ExprSyntax("Encoding::extractUnderlyingErrors(\($0))") }
                let errors: ExprSyntax =
                    switch (calls.first, calls.count) {
                    case (nil, _): "[]"
                    case (let only?, 1): only
                    default: "\(ArrayExprSyntax { calls.map { ArrayElementSyntax(expression: $0) } }).flatMap(\\.self)"
                    }
                errors
            }
        }
        let members: [DeclSyntax] = [
            "\(analysis.access) var caseName: Swift::String { \(switchExpression(ExprSyntax("self"), cases: labels)) }",
            "\(analysis.access) var wireCase: (label: Swift::String, words: Swift::String, values: [Swift::String]) { \(switchExpression(ExprSyntax("self"), cases: wire)) }",
            "\(analysis.access) var underlyingErrors: [any Swift::Error] { \(switchExpression(ExprSyntax("self"), cases: underlying)) }"
        ]

        let requested = Set(protocols.compactMap(nominalName))
        let payloads = guaranteedTypes(in: nodes) { ($0.parameterClause?.parameters ?? []).flatMap { tupleLeaves(of: $0.type) } }
        let equalityNames = ["Self", unescape(analysis.declaration.name)]
        let customEquality = analysis.members.lazy.compactMap({ $0.unconditional?.as(FunctionDeclSyntax.self) }).contains { function in
            let parameters = function.signature.parameterClause.parameters
            return function.name.text == "==" && function.modifiers.contains { $0.name.tokenKind == .keyword(.static) } && parameters.count == 2
                && parameters.allSatisfy { nominalName(of: $0.type).map(equalityNames.contains) ?? false }
        }
        let reason = extensionDeclaration(
            of: type, conformingTo: protocols.filter { ["ErrorReason", "Sendable"].contains(nominalName(of: $0) ?? "") },
            whereClause: whereClause(for: payloads, conformingTo: "Swift::Sendable", on: analysis)
        ) {
            tagWitness.map { [MemberBlockItemSyntax(decl: $0)] } ?? []
            members.map { MemberBlockItemSyntax(decl: $0) }
        }
        let equatable: [ExtensionDeclSyntax] =
            !requested.contains("Equatable")
            ? []
            : customEquality
                ? [extensionDeclaration(of: type, conformingTo: ["Swift::Equatable"]) {}]
                : analysis.genericNames.isEmpty
                    ? [] : [extensionDeclaration(of: type, conformingTo: ["Swift::Equatable"], whereClause: whereClause(for: payloads, conformingTo: "Swift::Equatable", on: analysis)) {}]
        return [reason] + equatable
    }

    // --- [IDENTITY]

    private static func explicitTag(in attribute: AttributeSyntax) throws(DiagnosticsError) -> String? {
        switch attribute.argument(named: "tag") {
        case nil: nil
        case let argument? where argument.is(NilLiteralExprSyntax.self): nil
        case let argument?:
            switch argument.as(StringLiteralExprSyntax.self)?.representedLiteralValue {
            case let tag?: tag
            case nil: throw DiagnosticsError(refusing: argument, "The error tag must be a string literal")
            }
        }
    }

    private static func defaultTag(of analysis: AnnotatedEnum) -> String {
        let name = unescape(analysis.declaration.name)
        return switch name {
        case "Reason":
            analysis.owner?.asProtocol((any NamedDeclSyntax).self).map { unescape($0.name) } ?? analysis.owner?.as(ExtensionDeclSyntax.self).flatMap { nominalName(of: $0.extendedType) }
                ?? "ReasonError"
        case let error where error.hasSuffix("Error"): error
        default: (name.hasSuffix("Reason") ? String(name.dropLast("Reason".count)) : name) + "Error"
        }
    }

    private static func camelToWords(_ label: String) -> String {
        let words = /(?:[\p{Lu}\p{Lt}]\p{M}*+)+(?![\p{Ll}\p{Lm}\p{Lo}])|(?:[\p{Lu}\p{Lt}]\p{M}*+)?(?:[\p{Ll}\p{Lm}\p{Lo}]\p{M}*+)+|(?:\p{N}\p{M}*+)+/
        return label.matches(of: words.matchingSemantics(.unicodeScalar)).map { $0.output.lowercased() }.joined(separator: " ")
    }

    // --- [PATTERNS]

    private static func bindCase(_ entry: EnumCaseElementSyntax, in context: some MacroExpansionContext) -> (PatternSyntax, [TokenSyntax]) {
        let bindings = (entry.parameterClause?.parameters ?? []).map { bind($0.type, in: context) }
        return (enumCasePattern(entry.name, binding: bindings.map(\.pattern)), bindings.flatMap(\.leaves))
    }

    private static func bind(_ type: TypeSyntax, in context: some MacroExpansionContext) -> (pattern: PatternSyntax, leaves: [TokenSyntax]) {
        let elements = type.as(TupleTypeSyntax.self)?.elements ?? []
        switch (elements.first, elements.count) {
        case (nil, _):
            let name = context.makeUniqueName("value")
            return (PatternSyntax(IdentifierPatternSyntax(identifier: name)), [name])
        case (let only?, 1): return bind(only.type, in: context)
        default:
            let parts = elements.map { bind($0.type, in: context) }
            let tuple = TuplePatternSyntax { parts.map { TuplePatternElementSyntax(pattern: $0.pattern) } }
            return (PatternSyntax(tuple), parts.flatMap(\.leaves))
        }
    }

    private static func tupleLeaves(of type: TypeSyntax) -> [TypeSyntax] {
        switch type.as(TupleTypeSyntax.self) {
        case let tuple?: tuple.elements.flatMap { tupleLeaves(of: $0.type) }
        case nil: [type]
        }
    }
}

private func statusCodeArgument(of attribute: AttributeSyntax) -> ExprSyntax? { attribute.arguments?.as(LabeledExprListSyntax.self)?.first.flatMap { $0.label == nil ? $0.expression : nil } }

private func errorStorageMembers(macro: String, of attribute: AttributeSyntax, on declaration: some DeclGroupSyntax, in context: some MacroExpansionContext) throws(DiagnosticsError) -> [DeclSyntax] {
    let structDecl =
        switch declaration.as(StructDeclSyntax.self) {
        case let target?: target
        case nil: throw DiagnosticsError(refusing: attribute, "\(macro) requires a struct")
        }
    let access = memberAccess(on: structDecl, owner: context.lexicalContext.first?.asProtocol((any DeclGroupSyntax).self))
    let argument = statusCodeArgument(of: attribute)
    let type = argument?.as(MemberAccessExprSyntax.self)
    return switch (argument, type?.declName.baseName.tokenKind, type?.base) {
    case (.some, .keyword(.self), let code?):
        [
            "\(access) let code: \(code)", "\(access) static var errorDomain: Swift::String { \(attribute.argument(named: "domain") ?? "Swift::String(reflecting: \(code).self)") }",
            "\(access) var errorCode: Swift::Int { Swift::Int(\(attribute.argument(named: "value").map { path in ExprSyntax("code[keyPath: \(path)]") } ?? "code")) }",
            "\(access) var errorDescription: Swift::String? { name }", "\(access) var errorUserInfo: [Swift::String: Any] { [Foundation::NSLocalizedDescriptionKey: name] }",
            "\(access) init(_ code: \(code)) { self.code = code }"
        ]
    case (.some, _, _): throw DiagnosticsError(refusing: attribute, "Pass the native status code type as Type.self")
    case (nil, _, _):
        [
            "\(access) let reason: Reason", "\(access) static var errorDomain: Swift::String { errorTag }", "\(access) var errorDescription: Swift::String? { reason.formattedDescription }",
            "\(access) var recoverySuggestion: Swift::String? { reason.recoverySuggestion }",
            "\(access) var errorUserInfo: [Swift::String: Any] { Foundation::NSError.userInfo(underlying: reason.underlyingErrors) }", "\(access) init(_ reason: Reason) { self.reason = reason }"
        ]
    }
}
