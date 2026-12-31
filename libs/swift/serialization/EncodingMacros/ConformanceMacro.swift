internal import SwiftDiagnostics
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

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

protocol ConformanceMacro: ExtensionMacro {
    associatedtype Target: DeclGroupSyntax, WithGenericParametersSyntax

    static func conformances(of declaration: AnnotatedDeclaration<Target>) throws(DiagnosticsError) -> [Conformance]
}

extension ConformanceMacro {
    static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(any Error) -> [ExtensionDeclSyntax] {
        let described = try AnnotatedDeclaration<Target>(declaration, named: type, annotatedBy: attribute, in: context)
        let stated: Set<String> = described.stated
        let requested: [String] = protocols.map { "::\($0.trimmedDescription)" }
        let parts = try conformances(of: described).map { conformance -> (type: String?, requirements: String, members: [DeclSyntax]) in
            let members = conformance.members.filter { stated.isDisjoint(with: $0.witnesses) }
            let requirements: [String] = members.isEmpty ? [] : described.requirements(of: conformance)
            let isRequested = requested.contains { conformance.type?.hasSuffix($0) == true }
            return (type: isRequested ? conformance.type : nil, requirements: requirements.joined(separator: ", "), members: members)
        }
        let clauses: [String] = parts.map { part in part.requirements }.distinct
        return try clauses.compactMap { clause -> ExtensionDeclSyntax? in
            let group = parts.filter { part in part.requirements == clause }
            let inherited: String = group.compactMap { part in part.type }.joined(separator: ", ")
            let members: [MemberBlockItemSyntax] = group.flatMap { part in part.members }.map { MemberBlockItemSyntax(decl: $0) }
            let suffix: String = (inherited.isEmpty ? "" : ": \(inherited)") + (clause.isEmpty ? "" : " where \(clause)")
            let header: SyntaxNodeString = "\(raw: described.availability)nonisolated extension \(type.trimmed)\(raw: suffix)"
            return inherited.isEmpty && members.isEmpty ? nil : try ExtensionDeclSyntax(header) { members }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [String] {
    fileprivate var distinct: [String] { indices.filter { !self[..<$0].contains(self[$0]) }.map { self[$0] } }
}

// --- [WITNESSES]

extension AnnotatedDeclaration where Target: WithGenericParametersSyntax {
    fileprivate func requirements(of conformance: Conformance) -> [String] {
        let parameters: [GenericParameterSyntax] = target.genericParameterClause?.parameters.filter { $0.specifier == nil } ?? []
        return parameters.flatMap { parameter -> [String] in
            let fields = conformance.fields.filter { field in field.type.references(parameter.name.unescaped) }
            let constraints: [String] = fields.compactMap { field in field.requirement ?? conformance.type }
            return constraints.distinct.map { constraint in "\(parameter.name.text): \(constraint)" }
        }
    }
}

extension AnnotatedDeclaration {
    var stated: Set<String> { Set(members.flatMap { member in member.witnesses }) }

    func coding(
        _ direction: CodingDirection, _ fields: [(type: TypeSyntax, requirement: String?)], keyedBy key: String, body: (_ coder: TokenSyntax, _ container: TokenSyntax) -> [String]
    ) -> Conformance {
        let (coder, container) = (context.makeUniqueName(direction == .encode ? "encoder" : "decoder"), context.makeUniqueName("fields"))
        let statements = body(coder, container).joined(separator: "\n")
        let isRead = statements.contains(container.text)
        let member: DeclSyntax =
            switch direction {
            case .encode:
                """
                \(raw: access)func encode(to \(coder): any Swift::Encoder) throws(any Swift::Error) {
                \(raw: isRead ? "var \(container)" : "_") = \(coder).container(keyedBy: \(raw: key).self)
                \(raw: statements)
                }
                """
            case .decode:
                """
                \(raw: access)init(from \(coder): any Swift::Decoder) throws(any Swift::Error) {
                \(raw: isRead ? "let \(container)" : "_") = try \(coder).container(keyedBy: \(raw: key).self)
                \(raw: statements)
                }
                """
            }
        return Conformance(type: "Swift::\(direction.rawValue)", fields: fields, members: [member])
    }
}

extension DeclSyntax {
    fileprivate var witnesses: [String] {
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

// --- [TYPE_REFERENCES]

extension TypeSyntax {
    fileprivate var unqualified: String {
        let selected: String = source.replacing("Swift::", with: "")
        let local: String = selected.replacing("Swift.", with: "")
        return String(local.trimmingPrefix("any"))
    }

    fileprivate func references(_ parameter: String) -> Bool {
        tokens(viewMode: .sourceAccurate).contains { token in
            let owner = token.parent?.as(IdentifierTypeSyntax.self)?.parent
            return owner.map { !$0.is(MemberTypeSyntax.self) && !$0.is(MetatypeTypeSyntax.self) } == true && token.unescaped == parameter
        }
    }
}

// --- [CASES]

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
