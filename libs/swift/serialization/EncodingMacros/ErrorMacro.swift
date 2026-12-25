public import SwiftDiagnostics
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct DomainErrorMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of _: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let target = try requireAnnotatedEnum(macro: "@DomainError", declaration: declaration, in: context)
        let owners = context.lexicalContext.compactMap { scope in
            scope.asProtocol((any NamedDeclSyntax).self).map { unescape($0.name) } ?? scope.as(ExtensionDeclSyntax.self)?.extendedType.trimmedDescription
        }
        let domain = (owners.reversed() + [unescape(target.declaration.name)]).joined(separator: ".")
        let members: KeyValuePairs<String, DeclSyntax> = [
            "errorDomain": "\(target.access) static var errorDomain: Swift::String { \(literal: domain) }",
            "reason": "\(target.access) var reason: Encoding::ErrorReason { \(raw: reasonSwitch(over: target, in: context)) }",
            "errorDescription": "\(target.access) var errorDescription: Swift::String? { reason.description }",
            "recoverySuggestion": "\(target.access) var recoverySuggestion: Swift::String? { underlyingRecoverySuggestion }",
            "errorUserInfo": "\(target.access) var errorUserInfo: [Swift::String: Any] { foundationUserInfo }"
        ]
        let aggregate: [(key: String, value: DeclSyntax)] =
            target.cases.flatMap(\.values).contains { entry in unescape(entry.name) == "aggregate" }
            ? [("aggregateCase", "\(target.access) static var aggregateCase: CasePaths.AnyCasePath<Self, [Self]> { allCasePaths.aggregate }")] : []
        let declared = Set(
            target.members.flatMap(\.values).compactMap { $0.as(VariableDeclSyntax.self) }.flatMap(\.bindings).compactMap {
                $0.pattern.as(IdentifierPatternSyntax.self).map { unescape($0.identifier) }
            })
        return [
            extensionDeclaration(of: type, conformingTo: protocols.isEmpty ? [] : ["Encoding::DomainError"]) {
                (members + aggregate).filter { !declared.contains($0.key) }.map { MemberBlockItemSyntax(decl: $0.value) }
            }
        ]
    }
}

public struct CaseDescriptionMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of _: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let target = try requireAnnotatedEnum(macro: "@CaseDescription", declaration: declaration, in: context)
        return [
            extensionDeclaration(of: type, conformingTo: protocols.isEmpty ? [] : ["Swift::CustomStringConvertible"]) {
                "\(target.access) var description: Swift::String { let reason: Encoding::ErrorReason = \(raw: reasonSwitch(over: target, in: context)); return reason.description }" as DeclSyntax
            }
        ]
    }
}

private func reasonSwitch(over target: AnnotatedEnum, in context: some MacroExpansionContext) -> String {
    let arms = target.cases.flatMap(\.values).map { entry in
        let payload = (entry.parameterClause?.parameters ?? []).indices.map { _ in context.makeUniqueName("value").text }
        let pattern = payload.isEmpty ? "" : "(\(payload.map { "let \($0)" }.joined(separator: ", ")))"
        return "case .\(entry.name.trimmed)\(pattern): Encoding::ErrorReason(\(([ExprSyntax(literal: unescape(entry.name)).description] + payload).joined(separator: ", ")))"
    }
    return "switch self { \(arms.joined(separator: "\n")) }"
}
