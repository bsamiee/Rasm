internal import SwiftDiagnostics
internal import SwiftParser
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

protocol ConformanceMacro: ExtensionMacro, Sendable {
    associatedtype Target: DeclGroupSyntax

    static func conformances(of declaration: AnnotatedDeclaration<Target>) throws(DiagnosticsError) -> [Conformance]
}

extension ConformanceMacro {
    static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let described = try AnnotatedDeclaration<Target>(declaration, named: type, annotatedBy: attribute, in: context)
        let roles = try conformances(of: described)
        let requested = protocols.flatMap { $0.requests("Codable", in: "Swift") ? CodingDirection.allCases.map(\.type) : [$0] }
        let groups: [[Conformance]] =
            roles.allSatisfy(\.requirements.isEmpty)
            ? [roles]
            : roles.indices.compactMap { index in
                let matches = roles[index].sharesRequirements
                return roles[..<index].contains(where: matches) ? nil : roles[index...].filter(matches)
            }
        return groups.compactMap { group in
            let inherited = group.compactMap { $0.inheritance(in: requested) }
            let members = group.flatMap(\.members).map { MemberBlockItemSyntax(decl: $0) }
            return inherited.isEmpty && members.isEmpty
                ? nil
                : ExtensionDeclSyntax(
                    attributes: described.availability, modifiers: [DeclModifierSyntax(name: .keyword(.nonisolated))], extendedType: described.type.trimmed,
                    inheritanceClause: inherited.isEmpty ? nil : InheritanceClauseSyntax { inherited }, genericWhereClause: group.first?.clause
                ) { members }
        }
    }
}

struct Conformance {
    let type: TypeSyntax?
    var requirements: [(type: TypeSyntax, requirement: TypeSyntax)] = []
    let members: [DeclSyntax]

    fileprivate func sharesRequirements(with other: Self) -> Bool { requirements.elementsEqual(other.requirements, by: ==) }

    fileprivate var clause: GenericWhereClauseSyntax? {
        let bounds = requirements.map { bound in GenericRequirementSyntax(requirement: .conformanceRequirement(ConformanceRequirementSyntax(leftType: bound.type, rightType: bound.requirement))) }
        return bounds.isEmpty ? nil : GenericWhereClauseSyntax { bounds }
    }

    fileprivate func inheritance(in protocols: [TypeSyntax]) -> InheritedTypeSyntax? {
        type?.as(IdentifierTypeSyntax.self).flatMap { role in
            let module = role.moduleSelector?.moduleName.unescaped ?? ""
            return protocols.first { $0.requests(role.name.unescaped, in: module) }.map { InheritedTypeSyntax(type: $0.is(MemberTypeSyntax.self) ? $0.trimmed : TypeSyntax(role)) }
        }
    }
}

enum CodingDirection: CaseIterable {
    case encode, decode

    private static let encodable: TypeSyntax = "Swift::Encodable"
    private static let decodable: TypeSyntax = "Swift::Decodable"

    fileprivate var type: TypeSyntax { self == .encode ? Self.encodable : Self.decodable }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WITNESSES] -----------------------------------------------------------------------

extension AnnotatedDeclaration<EnumDeclSyntax> {
    func property(_ name: String, isStatic: Bool = false, _ member: (TokenSyntax) -> DeclSyntax) -> DeclSyntax? {
        let stated = members.lazy.compactMap { $0.as(VariableDeclSyntax.self) }.contains { variable in
            variable.modifiers.contains(anyOf: .static, .class) == isStatic && variable.bindings.contains { binding in binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.unescaped == name }
        }
        return stated ? nil : member(.identifier(name))
    }
}

extension AnnotatedDeclaration {
    func coding(
        _ direction: CodingDirection, _ requirements: [(type: TypeSyntax, requirement: TypeSyntax?)], keyedBy key: String?, body: (_ coder: TokenSyntax, _ container: TokenSyntax) -> [String]
    ) -> Conformance {
        stated.contains(direction)
            ? Conformance(type: direction.type, members: [])
            : Conformance(type: direction.type, requirements: requirements.map { ($0.type, $0.requirement ?? direction.type) }, members: [method(direction, key, body)])
    }

    private func method(_ direction: CodingDirection, _ key: String?, _ body: (TokenSyntax, TokenSyntax) -> [String]) -> DeclSyntax {
        let (coder, container) = (context.makeUniqueName(direction == .encode ? "encoder" : "decoder"), context.makeUniqueName("fields"))
        let statements = body(coder, container)
        let (signature, binding, call) =
            switch direction {
            case .encode: ("func encode(to \(coder): any Swift::Encoder)", "var \(container)", "\(coder)")
            case .decode: ("init(from \(coder): any Swift::Decoder)", "let \(container)", "try \(coder)")
            }
        let accessFields = key.map { "\(statements.isEmpty ? "_" : binding) = \(call).container(keyedBy: \($0).self)" } ?? ""
        let source: String = statements.joined(separator: "\n")
        return """
            \(raw: access)\(raw: signature) throws(any Swift::Error) {
            \(raw: accessFields)
            \(raw: source)
            }
            """
    }

    func requirements(for fields: @autoclosure () -> [(type: TypeSyntax, requirement: TypeSyntax?)]) -> [(type: TypeSyntax, requirement: TypeSyntax?)] {
        let selected = parameters.isEmpty ? [] : fields()
        let ordinary = Set(selected.lazy.filter { $0.requirement == nil }.flatMap { Syntax($0.type).references })
        let directional = parameters.compactMap { ordinary.contains($0.unescaped) ? TypeSyntax(IdentifierTypeSyntax(name: $0)) : nil }
        let custom = selected.filter { $0.requirement != nil }
        let visible = Set(parameters.lazy.map(\.unescaped))
        let extra = custom.indices.compactMap { index -> (type: TypeSyntax, requirement: TypeSyntax?)? in
            let field = custom[index]
            let repeated = custom[..<index].contains { $0.requirement == field.requirement && $0.type.matches(field.type) }
            return repeated || visible.isDisjoint(with: Syntax(field.type).references) ? nil : (field.type.trimmed, field.requirement)
        }
        return directional.map { ($0, nil) } + extra
    }
}

extension DeclSyntax {
    var codingWitness: CodingDirection? {
        switch self.as(DeclSyntaxEnum.self) {
        case .functionDecl(let method)
        where method.name.unescaped == "encode" && !method.modifiers.contains(anyOf: .static, .class, .mutating) && method.isConcrete && method.signature.accepts("to", "Encoder"): .encode
        case .initializerDecl(let initializer) where initializer.optionalMark == nil && initializer.isConcrete && initializer.signature.accepts("from", "Decoder"): .decode
        default: nil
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
    private var arguments: GenericArgumentListSyntax? { self.as(IdentifierTypeSyntax.self)?.genericArgumentClause?.arguments ?? self.as(MemberTypeSyntax.self)?.genericArgumentClause?.arguments }
    var specialization: TypeSyntax? { arguments.flatMap { $0.count == 1 ? $0.first?.argument.as(TypeSyntax.self) : nil } }

    fileprivate func requests(_ name: String, in module: String) -> Bool {
        let identifier = self.as(IdentifierTypeSyntax.self)
        return arguments == nil
            && (self.name(in: module) == name || identifier?.moduleSelector == nil && (identifier?.name.text == "\(module)::\(name)" || identifier?.name.text == "\(module).\(name)"))
    }

    func matches(_ other: TypeSyntax) -> Bool { tokens(viewMode: .sourceAccurate).elementsEqual(other.tokens(viewMode: .sourceAccurate)) { first, second in first.unescaped == second.unescaped } }

    fileprivate func isSwift(_ name: String) -> Bool {
        switch self.as(TypeSyntaxEnum.self) {
        case .tupleType(let tuple) where tuple.elements.isEmpty: name == "Void"
        case .tupleType(let tuple) where tuple.elements.count == 1: tuple.elements.first?.type.isSwift(name) == true
        case .someOrAnyType(let type) where type.someOrAnySpecifier.tokenKind == .keyword(.any): type.constraint.isSwift(name)
        default: arguments == nil && self.name(in: "Swift") == name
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

// --- [ENUM_CASES] ----------------------------------------------------------------------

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

extension TokenSyntax {
    fileprivate var argumentLabel: String {
        let label = unescaped
        return text == label || (label != "_" && label != "inout" && label.isValidSwiftIdentifier(for: .memberAccess)) ? label : text
    }
}
