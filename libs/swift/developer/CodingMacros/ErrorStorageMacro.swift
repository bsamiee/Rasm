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
