internal import SwiftDiagnostics
internal import SwiftParser
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct ErrorStorageMacro: MemberMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax, conformingTo _: [TypeSyntax], in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        let access = memberAccess(on: declaration, owner: context.lexicalContext.first?.asProtocol((any DeclGroupSyntax).self))
        let argument = attribute.arguments?.as(LabeledExprListSyntax.self)?.first?.expression
        let type = argument?.as(MemberAccessExprSyntax.self)
        // Emit the Foundation witnesses on the concrete type. Otherwise clients that import only
        // its declaring module can select Foundation's default implementations instead.
        let fields: [VariableDeclSyntax]
        let initializer: InitializerDeclSyntax
        switch (declaration.is(StructDeclSyntax.self), argument, type?.declName.baseName.tokenKind, type?.base) {
        case (false, _, _, _): throw MacroExpansionErrorMessage("@ErrorStorage requires a struct")
        case (true, _, .keyword(.self), let code?):
            let domain = attribute.argument(named: "domain") ?? ExprSyntax("Swift::String(reflecting: \(code).self)")
            let value = attribute.argument(named: "value").map { path in ExprSyntax("code[keyPath: \(path)]") } ?? ExprSyntax("code")
            fields = try [
                VariableDeclSyntax("let code: \(code)"), VariableDeclSyntax("static var errorDomain: Swift::String { \(domain) }"),
                VariableDeclSyntax("var errorCode: Swift::Int { Swift::Int(\(value)) }"), VariableDeclSyntax("var errorDescription: Swift::String? { name }"),
                VariableDeclSyntax("var errorUserInfo: [Swift::String: Any] { [Foundation::NSLocalizedDescriptionKey: name] }")
            ]
            initializer = try InitializerDeclSyntax("init(_ code: \(code)) { self.code = code }")
        case (true, .some, _, _): throw MacroExpansionErrorMessage("Pass the native status code type as Type.self")
        case (true, nil, _, _):
            fields = try [
                VariableDeclSyntax("let subject: Swift::String"), VariableDeclSyntax("let reason: Reason"), VariableDeclSyntax("static var errorDomain: Swift::String { errorTag }"),
                VariableDeclSyntax(#"var errorDescription: Swift::String? { customMessage ?? reason.errorDescription(for: subject) ?? "\(subject) \(reason.formattedDescription)" }"#),
                VariableDeclSyntax("var recoverySuggestion: Swift::String? { reason.recoverySuggestion(for: subject) }"),
                VariableDeclSyntax("var errorUserInfo: [Swift::String: Any] { Foundation::NSError.userInfo(underlying: underlyingErrors) }")
            ]
            initializer = try InitializerDeclSyntax("init(subject: Swift::String, reason: Reason)") {
                ExprSyntax("self.subject = subject")
                ExprSyntax("self.reason = reason")
            }
        }
        return fields.map { field in
            let modifiers = DeclModifierListSyntax {
                access
                field.modifiers
            }
            return DeclSyntax(field.with(\.modifiers, modifiers))
        } + [DeclSyntax(initializer.with(\.modifiers, access))]
    }
}

public struct ErrorReasonMacro: ExtensionMacro, Sendable {
    // --- [EXPANSION]

    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        let analysis = try requireAnnotatedEnum(macro: "@ErrorReason", declaration: declaration, in: context)
        let nodes = analysis.cases
        let diagnostics = collisionDiagnostics(in: nodes, keyedBy: { unescape($0.name) }) { entry, name in
            Diagnostic(node: entry.name, message: MacroExpansionErrorMessage("Duplicate or overloaded case '\(name)' is not supported by @ErrorReason"))
        }
        try validate(diagnostics, in: context)

        let tag = try explicitTag(in: attribute)
        let overrides = analysis.members.flatMap { node in
            node.projecting { member -> [PatternBindingSyntax] in
                switch member.as(VariableDeclSyntax.self) {
                case let variable? where variable.modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) }):
                    variable.bindings.filter { $0.pattern.as(IdentifierPatternSyntax.self).map { unescape($0.identifier) } == "errorTag" }
                default: []
                }
            }
        }
        switch (tag, overrides.first) {
        case (.some, .some):
            throw DiagnosticsError(diagnostics: [Diagnostic(node: attribute, message: MacroExpansionErrorMessage("Specify the error tag in @ErrorReason or with a static errorTag witness"))])
        default: break
        }
        let tagValue = tag ?? defaultTag(of: analysis)
        let tagDecl = try VariableDeclSyntax("static var errorTag: Swift::String") { ExprSyntax(literal: tagValue) }.with(\.modifiers, analysis.access + [DeclModifierSyntax(name: .keyword(.static))])
        let tagWitness = synthesize(DeclSyntax(tagDecl), unless: overrides)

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
        let caseName = try VariableDeclSyntax("var caseName: Swift::String") { SwitchExprSyntax(subject: ExprSyntax("self"), cases: labels) }.with(\.modifiers, analysis.access)
        let wireDecl = try VariableDeclSyntax("var wireCase: (label: Swift::String, words: Swift::String, values: [Swift::String])") { SwitchExprSyntax(subject: ExprSyntax("self"), cases: wire) }
            .with(\.modifiers, analysis.access)
        let underlyingDecl = try VariableDeclSyntax("var underlyingErrors: [any Swift::Error]") { SwitchExprSyntax(subject: ExprSyntax("self"), cases: underlying) }.with(\.modifiers, analysis.access)

        let reasonProtocols = protocols.filter { ["ErrorReason", "Equatable"].contains(nominalName(of: $0) ?? "") }
        let payloads = guaranteedTypes(in: nodes) { ($0.parameterClause?.parameters ?? []).flatMap { tupleLeaves(of: $0.type) } }
        let equalityNames = ["Self", unescape(analysis.declaration.name)]
        let needsEquality =
            reasonProtocols.contains { nominalName(of: $0) == "Equatable" }
            && !analysis.members.lazy.compactMap({ $0.unconditional?.as(FunctionDeclSyntax.self) }).contains { function in
                let parameters = function.signature.parameterClause.parameters
                return function.name.text == "==" && function.modifiers.contains { $0.name.tokenKind == .keyword(.static) } && parameters.count == 2
                    && parameters.allSatisfy { nominalName(of: $0.type).map(equalityNames.contains) ?? false }
            }
        let equatable = needsEquality ? whereClause(for: payloads, conformingTo: "Swift::Equatable", on: analysis) : nil
        let reason = extensionDeclaration(of: type, conformingTo: reasonProtocols, whereClause: equatable) {
            tagWitness.map { [MemberBlockItemSyntax(decl: $0)] } ?? []
            caseName
            wireDecl
            underlyingDecl
        }
        let sendableProtocols = protocols.filter { nominalName(of: $0) == "Sendable" }
        return sendableProtocols.isEmpty
            ? [reason] : [reason, extensionDeclaration(of: type, conformingTo: sendableProtocols, whereClause: whereClause(for: payloads, conformingTo: "Swift::Sendable", on: analysis)) {}]
    }

    // --- [IDENTITY]

    private static func explicitTag(in attribute: AttributeSyntax) throws -> String? {
        switch attribute.argument(named: "tag") {
        case nil: nil
        case let argument? where argument.is(NilLiteralExprSyntax.self): nil
        case let argument?:
            switch argument.as(StringLiteralExprSyntax.self)?.representedLiteralValue {
            case let tag?: tag
            case nil: throw DiagnosticsError(diagnostics: [Diagnostic(node: argument, message: MacroExpansionErrorMessage("The error tag must be a string literal"))])
            }
        }
    }

    private static func defaultTag(of analysis: AnnotatedEnum) -> String {
        let name = unescape(analysis.declaration.name)
        return switch name {
        case "Reason":
            analysis.owner?.asProtocol((any NamedDeclSyntax).self).map { unescape($0.name) } ?? analysis.owner?.as(ExtensionDeclSyntax.self).flatMap { nominalName(of: $0.extendedType) }
                ?? "ReasonError"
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
