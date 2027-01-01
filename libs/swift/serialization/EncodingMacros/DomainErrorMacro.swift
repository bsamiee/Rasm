internal import SwiftSyntax
internal import SwiftSyntaxBuilder

// --- [TYPES] ---------------------------------------------------------------------------

struct DomainErrorMacro: ConformanceMacro {
    static func conformances(of declaration: AnnotatedDeclaration<EnumDeclSyntax>) -> [Conformance] {
        let domain: DeclSyntax = "\(raw: declaration.access)static var errorDomain: Swift::String { \(literal: declaration.name) }"
        let (expression, count, aggregates) = declaration.reasons
        let reason: DeclSyntax = "\(raw: declaration.access)var reason: Encoding::ErrorReason { \(expression) }"
        let fallback = count == 1 ? "" : "\ndefault: [self]"
        let errors: [DeclSyntax] = aggregates ? ["\(raw: declaration.access)var errors: [Self] { switch self { case .aggregate(let errors): errors\(raw: fallback) } }"] : []
        return [Conformance(type: "Encoding::DomainError", members: [domain, reason] + errors)]
    }
}

struct CaseDescriptionMacro: ConformanceMacro {
    static func conformances(of declaration: AnnotatedDeclaration<EnumDeclSyntax>) -> [Conformance] {
        let (expression, count, _) = declaration.reasons
        let body = count == 0 ? "\(expression)" : "let reason: Encoding::ErrorReason = \(expression)\nreturn reason.description"
        let description: DeclSyntax = "\(raw: declaration.access)var description: Swift::String {\n\(raw: body)\n}"
        return [Conformance(type: "Swift::CustomStringConvertible", members: [description])]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AnnotatedDeclaration<EnumDeclSyntax> {
    fileprivate var reasons: (expression: ExprSyntax, count: Int, aggregates: Bool) {
        let cases = members.cases
        let aggregate = cases.first { $0.name.unescaped == "aggregate" && $0.parameters.count == 1 && $0.parameters.allSatisfy(isErrorList) }
        let arms = cases.map { entry -> String in
            let name = StringLiteralExprSyntax(content: entry.name.unescaped)
            return entry.arm(in: context) { values in
                let list = values.joined(separator: ", ")
                let payload = entry == aggregate ? "aggregating: \(list)" : "[\(list)]"
                return [values.isEmpty ? "Encoding::ErrorReason(\(name))" : "Encoding::ErrorReason(\(name), \(payload))"]
            }
        }
        return ("switch self {\n\(raw: arms.joined(separator: "\n"))\n}", cases.count, aggregate != nil)
    }

    private func isErrorList(_ parameter: EnumCaseParameterSyntax) -> Bool {
        let name = target.name.unescaped
        let parameters: [String] =
            target.genericParameterClause?.parameters.map { parameter in (parameter.specifier?.tokenKind == .keyword(.each) ? "repeateach" : "") + parameter.name.unescaped } ?? []
        let owners = ["Self", name, "\(name)<\(parameters.joined(separator: ","))>"]
        let type = parameter.type
        let element = type.as(ArrayTypeSyntax.self)?.element ?? (type.names("Array", in: "Swift") ? type.specialization : nil)
        return parameter.label == nil && element.map { owners.contains($0.source) } == true
    }
}
