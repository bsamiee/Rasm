internal import SwiftDiagnostics
internal import SwiftSyntax
internal import SwiftSyntaxMacros

// --- [MODELS] --------------------------------------------------------------------------

struct AnnotatedEnum: Sendable {
    let enumDecl: EnumDeclSyntax
    let acl: String
    let genericNames: [String]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func requireAnnotatedEnum(macro: String, declaration: some DeclGroupSyntax, in context: some MacroExpansionContext) throws -> AnnotatedEnum {
    guard let enumDecl = declaration.as(EnumDeclSyntax.self) else { throw MacroExpansionErrorMessage("\(macro) can only be attached to an enum") }
    let isNested = context.lexicalContext.contains { syntax in syntax.asProtocol((any DeclGroupSyntax).self) != nil }
    let visibilityDiagnostics: [Diagnostic] =
        isNested && enumDecl.modifiers.contains { modifier in modifier.name.tokenKind == .keyword(.private) }
        ? [Diagnostic(node: enumDecl, message: MacroExpansionErrorMessage("Nested \(macro) enums must be at least fileprivate"))] : []
    let parameters = enumDecl.genericParameterClause?.parameters ?? []
    let packDiagnostics = parameters.compactMap { parameter -> Diagnostic? in
        parameter.specifier == nil ? nil : Diagnostic(node: parameter, message: MacroExpansionErrorMessage("\(macro) does not support parameter packs"))
    }
    let diagnostics = visibilityDiagnostics + packDiagnostics
    guard diagnostics.isEmpty else { throw DiagnosticsError(diagnostics: diagnostics) }
    return AnnotatedEnum(enumDecl: enumDecl, acl: effectiveACL(for: enumDecl, in: context), genericNames: parameters.map(\.name.text))
}

func effectiveACL(for enumDecl: EnumDeclSyntax, in context: some MacroExpansionContext) -> String {
    accessPrefix(of: enumDecl.modifiers, includeInternal: true) ?? context.lexicalContext.lazy.compactMap { syntax in syntax.as(ExtensionDeclSyntax.self) }.first.flatMap { ext in
        accessPrefix(of: ext.modifiers, includeInternal: false)
    } ?? ""
}

func unescape(_ token: TokenSyntax) -> String { token.identifier?.name ?? token.trimmedDescription }

func nominalName(of type: TypeSyntax) -> String? {
    switch type.as(TypeSyntaxEnum.self) {
    case .identifierType(let identifier): identifier.name.text
    case .memberType(let member): member.name.text
    default: nil
    }
}

extension EnumCaseElementSyntax {
    var unlabeledPayload: TypeSyntax? {
        switch (parameterClause?.parameters.count, parameterClause?.parameters.first) {
        case (1, let only?) where only.firstName == nil || only.firstName?.tokenKind == .wildcard: only.type
        default: nil
        }
    }
}

private func accessPrefix(of modifiers: DeclModifierListSyntax, includeInternal: Bool) -> String? {
    modifiers.lazy.compactMap { modifier -> String? in
        switch (modifier.name.tokenKind, includeInternal) {
        case (.keyword(.public), _): "public "
        case (.keyword(.package), _): "package "
        case (.keyword(.internal), true), (.keyword(.fileprivate), true), (.keyword(.private), true): ""
        default: nil
        }
    }.first
}
