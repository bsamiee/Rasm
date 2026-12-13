public import SwiftDiagnostics
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct ErrorStorageMacro: MemberMacro, Sendable {
    /// Emits Foundation witnesses on the concrete type, as clients importing only its declaring module otherwise select Foundation's default implementations
    public static func expansion(
        of attribute: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax, conformingTo _: [TypeSyntax], in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [DeclSyntax] {
        let access = memberAccess(on: declaration, owner: context.lexicalContext.first?.asProtocol((any DeclGroupSyntax).self))
        let argument = attribute.arguments?.as(LabeledExprListSyntax.self)?.first?.expression
        let type = argument?.as(MemberAccessExprSyntax.self)
        return switch (declaration.is(StructDeclSyntax.self), argument, type?.declName.baseName.tokenKind, type?.base) {
        case (false, _, _, _): throw DiagnosticsError(refusing: attribute, "@ErrorStorage requires a struct")
        case (true, _, .keyword(.self), let code?):
            [
                "\(access) let code: \(code)", "\(access) static var errorDomain: Swift::String { \(attribute.argument(named: "domain") ?? "Swift::String(reflecting: \(code).self)") }",
                "\(access) var errorCode: Swift::Int { Swift::Int(\(attribute.argument(named: "value").map { path in ExprSyntax("code[keyPath: \(path)]") } ?? "code")) }",
                "\(access) var errorDescription: Swift::String? { name }", "\(access) var errorUserInfo: [Swift::String: Any] { [Foundation::NSLocalizedDescriptionKey: name] }",
                "\(access) init(_ code: \(code)) { self.code = code }"
            ]
        case (true, .some, _, _): throw DiagnosticsError(refusing: attribute, "Pass the native status code type as Type.self")
        case (true, nil, _, _):
            [
                "\(access) let reason: Reason", "\(access) static var errorDomain: Swift::String { errorTag }",
                "\(access) var errorDescription: Swift::String? { reason.formattedDescription }", "\(access) var recoverySuggestion: Swift::String? { reason.recoverySuggestion }",
                "\(access) var errorUserInfo: [Swift::String: Any] { Foundation::NSError.userInfo(underlying: reason.underlyingErrors) }",
                "\(access) init(_ reason: Reason) { self.reason = reason }"
            ]
        }
    }
}
