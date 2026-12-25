public import SwiftDiagnostics
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct DomainErrorMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let target = try AnnotatedEnum(declaration, annotatedBy: attribute, in: context)
        let owners = context.lexicalContext.compactMap { scope in
            scope.asProtocol((any NamedDeclSyntax).self).map { unescape($0.name) } ?? scope.as(ExtensionDeclSyntax.self)?.extendedType.trimmedDescription
        }
        let domain = StringLiteralExprSyntax(content: (owners.reversed() + [target.name]).joined(separator: "."))
        let members: KeyValuePairs<String, String> = [
            "errorDomain": "static var errorDomain: Swift::String { \(domain) }", "reason": "var reason: Encoding::ErrorReason { \(target.reasonSwitch) }",
            "errorDescription": "var errorDescription: Swift::String? { reason.description }", "recoverySuggestion": "var recoverySuggestion: Swift::String? { underlyingRecoverySuggestion }",
            "errorUserInfo": "var errorUserInfo: [Swift::String: Any] { foundationUserInfo }",
            "errors": "var errors: [Self] {\nswitch self {\ncase .aggregate(let errors): errors\ndefault: [self]\n}\n}"
        ]
        let holdsAggregate = target.cases.contains(where: \.holdsErrors)
        return extensionDeclaration(
            of: type, attachedTo: declaration, conformingTo: protocols.isEmpty ? [] : ["Encoding::DomainError"],
            members.filter { !target.properties.contains($0.key) && ($0.key != "errors" || holdsAggregate) }.map { target.access + $0.value })
    }
}

public struct CaseDescriptionMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let target = try AnnotatedEnum(declaration, annotatedBy: attribute, in: context)
        return extensionDeclaration(
            of: type, attachedTo: declaration, conformingTo: protocols.isEmpty ? [] : ["Swift::CustomStringConvertible"],
            ["\(target.access)var description: Swift::String { let reason: Encoding::ErrorReason = \(target.reasonSwitch); return reason.description }"])
    }
}

extension AnnotatedEnum {
    fileprivate var reasonSwitch: String {
        let arms = cases.map { entry in
            let payload = entry.parameters.map(\.binding).joined(separator: ", ")
            return "case \(entry.pattern): Encoding::ErrorReason(\(StringLiteralExprSyntax(content: entry.name)), \(entry.holdsErrors ? "aggregating: \(payload)" : "[\(payload)]"))"
        }
        return "switch self {\n\(arms.joined(separator: "\n"))\n}"
    }
}
