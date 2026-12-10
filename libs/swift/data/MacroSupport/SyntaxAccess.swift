import SwiftDiagnostics
package import SwiftSyntax
package import SwiftSyntaxMacros

// --- [MODELS] --------------------------------------------------------------------------

package struct AnnotatedEnum: Sendable {
    package let enumDecl: EnumDeclSyntax
    package let acl: String
    package let genericNames: [String]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func requireAnnotatedEnum(
    macro: String,
    declaration: some DeclGroupSyntax,
    in context: some MacroExpansionContext,
) throws -> AnnotatedEnum {
    guard let enumDecl = declaration.as(EnumDeclSyntax.self) else {
        throw MacroExpansionErrorMessage("\(macro) can only be attached to an enum")
    }
    let isNested = context.lexicalContext.contains { syntax in
        syntax.asProtocol((any DeclGroupSyntax).self) != nil
    }
    let visibilityDiagnostics: [Diagnostic] =
        isNested && enumDecl.modifiers.contains { modifier in modifier.name.tokenKind == .keyword(.private) }
        ? [Diagnostic(node: enumDecl, message: MacroExpansionErrorMessage("Nested \(macro) enums must be at least fileprivate"))]
        : []
    let parameters = enumDecl.genericParameterClause?.parameters ?? []
    let packDiagnostics = parameters.compactMap { parameter -> Diagnostic? in
        parameter.specifier == nil ? nil : Diagnostic(node: parameter, message: MacroExpansionErrorMessage("\(macro) does not support parameter packs"))
    }
    let diagnostics = visibilityDiagnostics + packDiagnostics
    guard diagnostics.isEmpty else { throw DiagnosticsError(diagnostics: diagnostics) }
    return AnnotatedEnum(
        enumDecl: enumDecl,
        acl: effectiveACL(for: enumDecl, in: context),
        genericNames: parameters.map(\.name.text),
    )
}

package func effectiveACL(for enumDecl: EnumDeclSyntax, in context: some MacroExpansionContext) -> String {
    let explicit = enumDecl.modifiers.lazy.compactMap { modifier -> String? in
        switch modifier.name.tokenKind {
            case .keyword(.public): "public "
            case .keyword(.package): "package "
            case .keyword(.internal), .keyword(.fileprivate), .keyword(.private): ""
            default: nil
        }
    }.first
    if let explicit { return explicit }
    return context.lexicalContext.lazy
        .compactMap { syntax in syntax.as(ExtensionDeclSyntax.self) }
        .first?
        .modifiers
        .lazy
        .compactMap { modifier -> String? in
            switch modifier.name.tokenKind {
                case .keyword(.public): "public "
                case .keyword(.package): "package "
                default: nil
            }
        }
        .first ?? ""
}

package func unescape(_ token: TokenSyntax) -> String {
    token.identifier?.name ?? token.trimmedDescription
}
