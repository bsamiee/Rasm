internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

struct DomainErrorMacro: ConformanceMacro {
    static func conformances(of declaration: AnnotatedDeclaration<EnumDeclSyntax>) -> [Conformance] {
        let domain = declaration.property("errorDomain", isStatic: true) { "\(raw: declaration.access)static var \($0): Swift::String { \(literal: declaration.name) }" }
        let cases = declaration.members.cases
        let aggregate = cases.first { $0.name.unescaped == "aggregate" && $0.parameters.count == 1 && $0.parameters.allSatisfy(declaration.isErrorList) }
        let reason = declaration.property("reason") { "\(raw: declaration.access)var \($0): Encoding::ErrorReason { \(raw: declaration.reasons(for: cases, aggregating: aggregate)) }" }
        let errors = aggregate.flatMap { entry in
            declaration.property("errors") { name in
                let fallback = cases.count == 1 ? "" : "\ndefault: [self]"
                return "\(raw: declaration.access)var \(name): [Self] { switch self { case .\(entry.name.trimmed)(let \(name)): \(name)\(raw: fallback) } }"
            }
        }
        return [Conformance(type: "Encoding::DomainError", members: [domain, reason, errors].compactMap(\.self))]
    }
}

struct CaseDescriptionMacro: ConformanceMacro {
    static func conformances(of declaration: AnnotatedDeclaration<EnumDeclSyntax>) -> [Conformance] {
        let description = declaration.property("description") { name in
            let cases = declaration.members.cases
            let expression = declaration.reasons(for: cases)
            let body = cases.isEmpty ? expression : "let reason: Encoding::ErrorReason = \(expression)\nreturn reason.description"
            return "\(raw: declaration.access)var \(name): Swift::String {\n\(raw: body)\n}"
        }
        return [Conformance(type: "Swift::CustomStringConvertible", members: [description].compactMap(\.self))]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AnnotatedDeclaration<EnumDeclSyntax> {
    fileprivate func reasons(for cases: [EnumCaseElementSyntax], aggregating aggregate: EnumCaseElementSyntax? = nil) -> String {
        let arms = cases.map { entry in
            entry.arm(in: context) { values in
                let name = entry.name.unescaped.makeLiteralSyntax()
                let list = values.joined(separator: ", ")
                let payload = entry == aggregate ? "aggregating: \(list)" : "[\(list)]"
                return [values.isEmpty ? "Encoding::ErrorReason(\(name))" : "Encoding::ErrorReason(\(name), \(payload))"]
            }
        }
        return "switch self {\n\(arms.joined(separator: "\n"))\n}"
    }

    fileprivate func isErrorList(_ parameter: EnumCaseParameterSyntax) -> Bool {
        let type = parameter.type
        let element = type.as(ArrayTypeSyntax.self)?.element ?? (type.name(in: "Swift") == "Array" ? type.specialization : nil)
        return parameter.label == nil && element.map { matches($0, scope: Syntax(target), owners: context.lexicalContext[...]) } == true
    }

    private func matches(_ type: TypeSyntax, scope: Syntax, owners: ArraySlice<Syntax>) -> Bool {
        func names(_ name: TokenSyntax, _ clause: GenericArgumentClauseSyntax?) -> Bool {
            let parameters = scope.asProtocol((any WithGenericParametersSyntax).self)?.genericParameterClause?.parameters
            return scope.asProtocol((any NamedDeclSyntax).self)?.name.identifier == name.identifier
                && (clause?.arguments.elementsEqual(parameters ?? []) { argument, parameter in
                    let reference =
                        parameter.specifier?.tokenKind == .keyword(.each)
                        ? argument.argument.as(PackExpansionTypeSyntax.self)?.repetitionPattern.as(PackElementTypeSyntax.self)?.pack.as(IdentifierTypeSyntax.self)
                        : argument.argument.as(IdentifierTypeSyntax.self)
                    return reference?.moduleSelector == nil && reference?.genericArgumentClause == nil && reference?.name.identifier == parameter.name.identifier
                } ?? true)
        }
        return switch (scope.as(ExtensionDeclSyntax.self), type.as(TypeSyntaxEnum.self)) {
        case (let owner?, _): owner.extendedType.matches(type)
        case (nil, .identifierType(let type)) where type.moduleSelector == nil && type.name.tokenKind == .keyword(.Self): scope.id == target.id && type.genericArgumentClause == nil
        case (nil, .identifierType(let type)) where type.moduleSelector == nil: (scope.id == target.id || owners.isEmpty) && names(type.name, type.genericArgumentClause)
        case (nil, .memberType(let type)) where type.moduleSelector == nil:
            names(type.name, type.genericArgumentClause) && owners.first.map { matches(type.baseType, scope: $0, owners: owners.dropFirst()) } == true
        default: false
        }
    }
}
