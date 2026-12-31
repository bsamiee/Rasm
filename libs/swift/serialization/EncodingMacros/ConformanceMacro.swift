internal import SwiftDiagnostics
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

protocol ConformanceMacro: ExtensionMacro, Sendable {
    associatedtype Target: DeclGroupSyntax, WithGenericParametersSyntax

    static func conformances(of declaration: AnnotatedDeclaration<Target>) throws(DiagnosticsError) -> [Conformance]
}

extension ConformanceMacro {
    static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let described = try AnnotatedDeclaration<Target>(declaration, named: type, annotatedBy: attribute, in: context)
        let requested = protocols.flatMap { $0.names("Codable", in: "Swift") ? [CodingDirection.encode.rawValue, CodingDirection.decode.rawValue] : [$0.source] }
        let parts = try conformances(of: described).map { conformance -> (type: String?, clause: GenericWhereClauseSyntax?, members: [DeclSyntax]) in
            let members = conformance.members.filter { described.stated.isDisjoint(with: $0.witnesses) }
            let clause = members.isEmpty ? nil : described.requirements(of: conformance)
            let inherited = conformance.type.flatMap { name in requested.first { name.hasSuffix("::\($0)") || name == $0.replacing(".", with: "::") }.map { $0.contains(".") ? $0 : name } }
            return (inherited, clause, members)
        }
        var clauses: Set<String?> = []
        return parts.filter { clauses.insert($0.clause?.description).inserted }.compactMap { part -> ExtensionDeclSyntax? in
            let group = parts.filter { $0.clause?.description == part.clause?.description }
            let inherited = group.compactMap(\.type).map { InheritedTypeSyntax(type: TypeSyntax(stringLiteral: $0)) }
            let members = group.flatMap(\.members).map { MemberBlockItemSyntax(decl: $0) }
            let inheritance = inherited.isEmpty ? nil : InheritanceClauseSyntax { inherited }
            return inherited.isEmpty && members.isEmpty
                ? nil
                : ExtensionDeclSyntax(
                    attributes: described.availability, modifiers: [DeclModifierSyntax(name: .keyword(.nonisolated))], extendedType: type.trimmed, inheritanceClause: inheritance,
                    genericWhereClause: part.clause
                ) { members }
        }
    }
}

struct Conformance {
    let type: String?
    var fields: [(type: TypeSyntax, requirement: String?)] = []
    let members: [DeclSyntax]
}

enum CodingDirection: String {
    case encode = "Encodable"
    case decode = "Decodable"

    var witness: String {
        switch self {
        case .encode: "encode(to:Encoder)"
        case .decode: "init(from:Decoder)"
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WITNESSES]

extension AnnotatedDeclaration {
    func coding(
        _ direction: CodingDirection, _ fields: [(type: TypeSyntax, requirement: String?)], keyedBy key: String, body: (_ coder: TokenSyntax, _ container: TokenSyntax) -> [String]
    ) -> Conformance {
        let (coder, container) = (context.makeUniqueName(direction == .encode ? "encoder" : "decoder"), context.makeUniqueName("fields"))
        let statements = body(coder, container).joined(separator: "\n")
        let binding = statements.contains(container.text) ? "\(direction == .encode ? "var" : "let") \(container)" : "_"
        let fieldsAccess = "\(binding) = \(direction == .decode ? "try " : "")\(coder).container(keyedBy: \(key).self)"
        let member: DeclSyntax =
            switch direction {
            case .encode:
                """
                \(raw: access)func encode(to \(coder): any Swift::Encoder) throws(any Swift::Error) {
                \(raw: target.is(EnumDeclSyntax.self) && binding == "_" ? "" : fieldsAccess)
                \(raw: statements)
                }
                """
            case .decode:
                """
                \(raw: access)init(from \(coder): any Swift::Decoder) throws(any Swift::Error) {
                \(raw: fieldsAccess)
                \(raw: statements)
                }
                """
            }
        return Conformance(type: "Swift::\(direction.rawValue)", fields: fields, members: [member])
    }
}

extension AnnotatedDeclaration where Target: WithGenericParametersSyntax {
    fileprivate func requirements(of conformance: Conformance) -> GenericWhereClauseSyntax? {
        let parameters: [GenericParameterSyntax] = target.genericParameterClause?.parameters.filter { $0.specifier == nil } ?? []
        let fields = parameters.isEmpty ? [] : conformance.fields.map { (names: Syntax($0.type).references, field: $0) }
        let bounds = parameters.flatMap { parameter -> [ConformanceRequirementSyntax] in
            fields.filter { $0.names.contains(parameter.name.unescaped) }.compactMap { _, field in
                let subject = field.requirement == nil ? TypeSyntax(IdentifierTypeSyntax(name: parameter.name.trimmed)) : field.type.trimmed
                return (field.requirement ?? conformance.type).map { ConformanceRequirementSyntax(leftType: subject, rightType: TypeSyntax(stringLiteral: $0)) }
            }
        }
        var seen: Set<String> = []
        let requirements = bounds.filter { seen.insert($0.source).inserted }.map { bound in GenericRequirementSyntax(requirement: .conformanceRequirement(bound)) }
        return requirements.isEmpty ? nil : GenericWhereClauseSyntax { requirements }
    }
}

extension DeclSyntax {
    var witnesses: [String] {
        switch self.as(DeclSyntaxEnum.self) {
        case .functionDecl(let method): [method.modifiers.scope + method.name.unescaped + method.signature.witness + method.generics]
        case .initializerDecl(let initializer): ["init\(initializer.optionalMark?.text ?? "")" + initializer.signature.witness + initializer.generics]
        case .variableDecl(let variable): variable.bindings.flatMap { $0.pattern.tokens(viewMode: .sourceAccurate) }.map { variable.modifiers.scope + $0.unescaped }
        default: []
        }
    }
}

extension DeclModifierListSyntax { fileprivate var scope: String { contains(anyOf: .static, .class) ? "static " : contains(anyOf: .mutating) ? "mutating " : "" } }
extension WithGenericParametersSyntax { fileprivate var generics: String { (genericParameterClause?.source ?? "") + (genericWhereClause?.source ?? "") } }

extension FunctionSignatureSyntax {
    fileprivate var witness: String {
        let parameters = parameterClause.parameters.map { "\($0.firstName.unescaped):\($0.modifiers.source)\($0.type.unqualified)\($0.ellipsis?.text ?? "")" }
        let result = returnClause?.type.unqualified ?? "Void"
        let effect = effectSpecifiers?.asyncSpecifier?.text ?? ""
        return "(\(parameters.joined()))" + effect + (result == "Void" || result == "()" ? "" : result)
    }
}

extension TypeSyntax {
    fileprivate var unqualified: String {
        switch self.as(TypeSyntaxEnum.self) {
        case .tupleType(let tuple) where tuple.elements.count == 1: tuple.elements.first?.type.unqualified ?? source
        case .someOrAnyType(let type) where type.someOrAnySpecifier.tokenKind == .keyword(.any): type.constraint.unqualified
        default: String(source.trimmingPrefix("Swift::").trimmingPrefix("Swift."))
        }
    }
}

extension Syntax {
    fileprivate var references: [String] {
        switch self.as(IdentifierTypeSyntax.self) {
        case let type? where type.genericArgumentClause == nil: type.moduleSelector == nil && parent?.kind != .memberType ? [type.name.unescaped] : []
        case _ where kind == .metatypeType || kind == .functionType || self.is(ExprSyntax.self): []
        default: children(viewMode: .sourceAccurate).flatMap(\.references)
        }
    }
}

// --- [ENUM_CASES]

extension [DeclSyntax] { var cases: [EnumCaseElementSyntax] { compactMap { $0.as(EnumCaseDeclSyntax.self) }.flatMap(\.elements) } }

extension EnumCaseElementSyntax {
    var parameters: EnumCaseParameterListSyntax { parameterClause?.parameters ?? [] }

    func applied(to arguments: [String]) -> String {
        let values = zip(parameters, arguments).map { parameter, argument -> String in
            let label: String? = parameter.label.map { "\($0.argumentLabel): " }
            return (label ?? "") + argument
        }
        return ".\(name.text)" + (values.isEmpty ? "" : "(\(values.joined(separator: ", ")))")
    }

    func arm(in context: some MacroExpansionContext, _ body: ([String]) -> [String]) -> String {
        let names: [String] = parameters.map { _ in context.makeUniqueName("value").text }
        let pattern = applied(to: names.map { name in "let \(name)" })
        return (["case \(pattern):"] + body(names)).joined(separator: "\n")
    }
}

extension EnumCaseParameterSyntax { var label: TokenSyntax? { firstName?.tokenKind == .wildcard ? nil : firstName } }

extension TokenSyntax { fileprivate var argumentLabel: String { ["_", "inout"].contains(unescaped) ? text : unescaped } }
