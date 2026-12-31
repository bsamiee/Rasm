internal import SwiftSyntax
internal import SwiftSyntaxBuilder

// --- [TYPES] ---------------------------------------------------------------------------

struct DomainErrorMacro: ConformanceMacro {
    static func conformances(of declaration: AnnotatedDeclaration<EnumDeclSyntax>) -> [Conformance] {
        let domain: DeclSyntax = "\(raw: declaration.access)static var errorDomain: Swift::String { \(literal: declaration.name) }"
        let reason: DeclSyntax = "\(raw: declaration.access)var reason: Encoding::ErrorReason { \(declaration.reasons) }"
        return [Conformance(type: "Encoding::DomainError", members: [domain, reason])]
    }
}

struct CaseDescriptionMacro: ConformanceMacro {
    static func conformances(of declaration: AnnotatedDeclaration<EnumDeclSyntax>) -> [Conformance] {
        let reasons = declaration.reasons
        let body = declaration.members.cases.isEmpty ? "\(reasons)" : "let reason: Encoding::ErrorReason = \(reasons)\nreturn reason.description"
        let description: DeclSyntax = "\(raw: declaration.access)var description: Swift::String {\n\(raw: body)\n}"
        return [Conformance(type: "Swift::CustomStringConvertible", members: [description])]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AnnotatedDeclaration<EnumDeclSyntax> {
    fileprivate var reasons: ExprSyntax {
        let arms = members.cases.map { entry -> String in
            let name = entry.name.unescaped.debugDescription
            return entry.arm(in: context) { values in
                let list = values.joined(separator: ", ")
                let payload = isAggregate(entry) ? "aggregating: \(list)" : "[\(list)]"
                return [values.isEmpty ? "Encoding::ErrorReason(\(name))" : "Encoding::ErrorReason(\(name), \(payload))"]
            }
        }
        return "switch self {\n\(raw: arms.joined(separator: "\n"))\n}"
    }

    private func isAggregate(_ entry: EnumCaseElementSyntax) -> Bool {
        let name = target.name.unescaped
        let parameters: [String] =
            target.genericParameterClause?.parameters.map { parameter in (parameter.specifier?.tokenKind == .keyword(.each) ? "repeateach" : "") + parameter.name.unescaped } ?? []
        let owners = ["Self", name, "\(name)<\(parameters.joined(separator: ","))>"]
        let arrays = owners.flatMap { owner -> [String] in ["[\(owner)]", "Array<\(owner)>", "Swift.Array<\(owner)>", "Swift::Array<\(owner)>"] }
        let isSingle = entry.name.unescaped == "aggregate" && entry.parameters.count == 1
        return isSingle && entry.parameters.allSatisfy { parameter in parameter.label == nil && arrays.contains(parameter.type.source) }
    }
}
