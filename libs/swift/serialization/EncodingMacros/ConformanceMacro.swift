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
        let requested = protocols.flatMap { $0.names("Codable", in: "Swift") ? CodingDirection.allCases.map(\.rawValue) : [$0.source] }
        let parts = try conformances(of: described).map { conformance -> (type: String?, clause: GenericWhereClauseSyntax?, members: [DeclSyntax]) in
            let members = described.stated.isEmpty ? conformance.members : conformance.members.filter { described.stated.isDisjoint(with: $0.witnesses) }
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

enum CodingDirection: String, CaseIterable {
    case encode = "Encodable"
    case decode = "Decodable"
}

enum Witness: Hashable {
    case coding(CodingDirection)
    case property(String, isStatic: Bool)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WITNESSES]

extension AnnotatedDeclaration {
    func coding(
        _ direction: CodingDirection, _ fields: [(type: TypeSyntax, requirement: String?)], keyedBy key: TypeSyntax?, body: (_ coder: TokenSyntax, _ container: TokenSyntax) -> [String]
    ) -> Conformance {
        let (coder, container) = (context.makeUniqueName(direction == .encode ? "encoder" : "decoder"), context.makeUniqueName("fields"))
        let statements = body(coder, container)
        let (signature, binding, call) =
            switch direction {
            case .encode: ("func encode(to \(coder): any Swift::Encoder)", "var \(container)", "\(coder)")
            case .decode: ("init(from \(coder): any Swift::Decoder)", "let \(container)", "try \(coder)")
            }
        let accessFields = key.map { "\(statements.isEmpty ? "_" : binding) = \(call).container(keyedBy: \($0).self)" } ?? ""
        let member: DeclSyntax = """
            \(raw: access)\(raw: signature) throws(any Swift::Error) {
            \(raw: accessFields)
            \(raw: statements.joined(separator: "\n"))
            }
            """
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
    var witnesses: [Witness] {
        switch self.as(DeclSyntaxEnum.self) {
        case .functionDecl(let method)
        where method.name.unescaped == "encode" && !method.modifiers.contains(anyOf: .static, .class, .mutating) && method.isConcrete && method.signature.accepts("to", "Encoder"):
            return [.coding(.encode)]
        case .initializerDecl(let initializer) where initializer.optionalMark == nil && initializer.isConcrete && initializer.signature.accepts("from", "Decoder"): return [.coding(.decode)]
        case .variableDecl(let variable):
            let isStatic = variable.modifiers.contains(anyOf: .static, .class)
            return variable.bindings.flatMap { $0.pattern.tokens(viewMode: .sourceAccurate) }.compactMap { $0.identifier.map { .property($0.name, isStatic: isStatic) } }
        default: return []
        }
    }
}

extension WithGenericParametersSyntax { fileprivate var isConcrete: Bool { genericParameterClause == nil && genericWhereClause == nil } }

extension FunctionSignatureSyntax {
    fileprivate func accepts(_ label: String, _ type: String) -> Bool {
        let parameter = parameterClause.parameters.first
        return effectSpecifiers?.asyncSpecifier == nil && returnClause?.type.isSwift("Void") != false && parameterClause.parameters.count == 1 && parameter?.firstName.unescaped == label
            && parameter?.modifiers.isEmpty == true && parameter?.ellipsis == nil && parameter?.type.isSwift(type) == true
    }
}

extension TypeSyntax {
    var specialization: TypeSyntax? {
        let clause = self.as(IdentifierTypeSyntax.self)?.genericArgumentClause ?? self.as(MemberTypeSyntax.self)?.genericArgumentClause
        return clause?.arguments.count == 1 ? clause?.arguments.first?.argument.as(TypeSyntax.self) : nil
    }

    fileprivate func isSwift(_ name: String) -> Bool {
        switch self.as(TypeSyntaxEnum.self) {
        case .tupleType(let tuple) where tuple.elements.isEmpty: name == "Void"
        case .tupleType(let tuple) where tuple.elements.count == 1: tuple.elements.first?.type.isSwift(name) == true
        case .someOrAnyType(let type) where type.someOrAnySpecifier.tokenKind == .keyword(.any): type.constraint.isSwift(name)
        case .identifierType(let type): type.name.unescaped == name && type.genericArgumentClause == nil && (type.moduleSelector?.moduleName.unescaped ?? "Swift") == "Swift"
        case .memberType(let type): type.name.unescaped == name && type.genericArgumentClause == nil && type.baseType.source == "Swift"
        default: false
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
