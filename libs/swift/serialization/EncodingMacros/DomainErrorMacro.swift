public import SwiftDiagnostics
public import SwiftSyntax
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
        let aggregate = target.cases.first(where: target.aggregates)
        func property(_ name: String, _ type: String, modifier: TokenSyntax? = nil, _ body: @autoclosure () -> String?) -> String? {
            target.properties.contains(name) ? nil : body().map { "\(target.access)\(modifier?.description ?? "")var \(name): \(type) { \($0) }" }
        }
        let members = [
            property("errorDomain", "Swift::String", modifier: .keyword(.static, trailingTrivia: .space), literal((owners.reversed() + [target.name]).joined(separator: "."))),
            property("reason", "Encoding::ErrorReason", target.reasonSwitch(aggregating: aggregate)), property("errorDescription", "Swift::String?", "reason.description"),
            property("recoverySuggestion", "Swift::String?", "underlyingRecoverySuggestion"), property("errorUserInfo", "[Swift::String: Any]", "foundationUserInfo"),
            property(
                "errors", "[Self]",
                aggregate.map { entry in
                    let fallback = target.cases.count > 1 ? "\ndefault: [self]" : ""
                    return "switch self {\ncase .\(entry.syntax.name.trimmed)(let errors): errors\(fallback)\n}"
                })
        ]
        return extensionDeclaration(of: type, attachedTo: declaration, conformingTo: protocols.isEmpty ? [] : ["Encoding::DomainError"], members.compactMap(\.self))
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
            ["\(target.access)var description: Swift::String { let reason: Encoding::ErrorReason = \(target.reasonSwitch())\nreturn reason.description }"])
    }
}

extension AnnotatedEnum {
    fileprivate func aggregates(_ entry: Case) -> Bool {
        entry.name == "aggregate" && entry.parameters.count == 1
            && entry.parameters.allSatisfy { parameter in
                let element: TypeSyntax? =
                    switch parameter.type.as(TypeSyntaxEnum.self) {
                    case .arrayType(let array): array.element
                    case .identifierType(let array) where array.name.text == "Array" && (array.moduleSelector == nil || array.moduleSelector?.moduleName.text == "Swift"):
                        array.genericArgumentClause?.arguments.first.flatMap { TypeSyntax($0.argument) }
                    case .memberType(let array) where array.baseType.as(IdentifierTypeSyntax.self)?.name.text == "Swift" && array.name.text == "Array":
                        array.genericArgumentClause?.arguments.first.flatMap { TypeSyntax($0.argument) }
                    default: nil
                    }
                return element?.as(IdentifierTypeSyntax.self).map { owner in
                    let arguments = owner.genericArgumentClause?.arguments.map { $0.argument.trimmedDescription }
                    let matches = unescape(owner.name) == name && (arguments == nil || arguments == genericNames)
                    return owner.moduleSelector == nil && (owner.name.tokenKind == .keyword(.Self) || matches)
                } ?? false
            }
    }

    fileprivate func reasonSwitch(aggregating aggregate: Case? = nil) -> String {
        let arms = cases.map { entry in
            let payload =
                switch entry.parameters.first {
                case nil: ""
                case let field? where entry.syntax == aggregate?.syntax: ", aggregating: \(field.binding)"
                case .some: ", [\(entry.parameters.map(\.binding).joined(separator: ", "))]"
                }
            return "case \(entry.pattern): Encoding::ErrorReason(\(literal(entry.name))\(payload))"
        }
        return "switch self {\n\(arms.joined(separator: "\n"))\n}"
    }
}
