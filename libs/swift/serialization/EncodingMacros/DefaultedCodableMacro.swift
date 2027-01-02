internal import SwiftDiagnostics
internal import SwiftParser
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

struct DefaultedCodableMacro: ConformanceMacro {
    private static let codingKeys = EnumDeclSyntax(
        modifiers: [DeclModifierSyntax(name: .keyword(.private))], name: .identifier("CodingKeys"),
        inheritanceClause: InheritanceClauseSyntax(inheritedTypes: [InheritedTypeSyntax(type: TypeSyntax("Swift::CodingKey"))]), memberBlock: MemberBlockSyntax(members: []))

    static func conformances(of declaration: AnnotatedDeclaration<StructDeclSyntax>) throws(DiagnosticsError) -> [Conformance] {
        let context = declaration.context
        let needed = CodingDirection.allCases.contains { !declaration.stated.contains($0) }
        let members = needed ? declaration.members : []
        let key = codingKeys.name.text
        let stated = members.first { $0.asProtocol((any NamedDeclSyntax).self)?.name.unescaped == key }
        let keys = try stated?.as(EnumDeclSyntax.self).map { keys throws(DiagnosticsError) in try Set(context.active(keys.memberBlock.members).map(\.decl).cases.map(\.name.unescaped)) }
        let variables = members.lazy.compactMap { $0.as(VariableDeclSyntax.self) }.filter { !$0.modifiers.contains(anyOf: .static, .class, .lazy) }
        let fields = try variables.map { variable throws(DiagnosticsError) in try variable.fields(for: keys, in: context) }.flatMap(\.self)
        let requirements = declaration.requirements(for: fields.compactMap(\.constraint))
        var generated: DeclSyntax {
            let cases = fields.map { MemberBlockItemSyntax(decl: EnumCaseDeclSyntax(elements: [EnumCaseElementSyntax(name: $0.name.trimmed)])) }
            return DeclSyntax(codingKeys.with(\.memberBlock.members, MemberBlockItemListSyntax(cases)))
        }
        let reader = declaration.coding(.decode, requirements, keyedBy: key) { _, container in
            let required = fields.compactMap { $0.isInitialized ? nil : $0.assignment(from: container) }
            return required + fields.compactMap { $0.isInitialized ? "if \(container).contains(.\($0.name.text)) { \($0.assignment(from: container)) }" : nil }
        }
        let writer = declaration.coding(.encode, requirements, keyedBy: key) { _, container in fields.map { "try \(container).encode(self.\($0.member), forKey: .\($0.name.text))" } }
        return [Conformance(type: nil, members: needed && stated == nil ? [generated] : []), reader, writer]
    }
}

private struct Field {
    enum Wrapper: String {
        case document = "JSONDocument"
        case keepingUnknown = "KeepingUnknown"
        case lossy = "Lossy"
        case seconds = "Seconds"
    }

    private static let secondsCodable: TypeSyntax = "Encoding::SecondsCodable"
    let name: TokenSyntax
    let type: TypeSyntax?
    let wrapper: Wrapper?
    let isInitialized: Bool

    var member: String { wrapper == nil ? name.text : name.backingName }
    var constraint: (type: TypeSyntax, requirement: TypeSyntax?)? { type.map { wrapper == .seconds ? ($0.wrappedType, Self.secondsCodable) : ($0, nil) } }

    func assignment(from container: TokenSyntax) -> String {
        let argument = wrapper == .seconds ? type.map { "Encoding::\(Wrapper.seconds.rawValue)<\($0.trimmed)>.self, " } : nil
        return "self.\(member) = try \(container).decode(\(argument ?? "")forKey: .\(name.text))"
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VariableDeclSyntax {
    fileprivate func fields(for keys: Set<String>?, in context: some MacroExpansionContext) throws(DiagnosticsError) -> [Field] {
        let isConstant = bindingSpecifier.tokenKind == .keyword(.let)
        let stored: [PatternBindingSyntax] = bindings.filter { $0.isStored && !(isConstant && $0.initializer != nil) }
        let unnamed = stored.lazy.map(\.pattern).filter { !$0.is(IdentifierPatternSyntax.self) }
        try context.report(unnamed.map { Diagnostic(.unsupportedPattern, at: $0, "Each field needs a name of its own") })
        let selected: [TokenSyntax?] = stored.map { binding in binding.pattern.as(IdentifierPatternSyntax.self).flatMap { keys?.contains($0.identifier.unescaped) == false ? nil : $0.identifier } }
        let active = selected.contains { $0 != nil } ? try context.active(attributes) : []
        let wrappers = active.compactMap { element in
            element.as(AttributeSyntax.self).map { attribute in
                let kind = attribute.attributeName.name(in: "Encoding").flatMap(Field.Wrapper.init(rawValue:))
                let arguments = attribute.arguments?.as(LabeledExprListSyntax.self)
                let initialized = arguments?.contains { kind == .document || $0.label?.unescaped == "wrappedValue" } == true
                return (kind: kind, type: attribute.attributeName, initialized: initialized)
            }
        }
        let wrapper = wrappers.first { $0.kind != nil }
        let initialized = wrappers.contains(where: \.initialized)
        let specialization = wrapper?.type.specialization
        func field(at index: Int, annotatedBy type: TypeSyntax?) -> Field? {
            selected[index].map { Field(name: $0, type: specialization ?? type, wrapper: wrapper?.kind, isInitialized: initialized || stored[index].initializer != nil) }
        }
        switch stored.count {
        case 0, 1: return stored.indices.compactMap { field(at: $0, annotatedBy: stored[$0].typeAnnotation?.type) }
        default:
            let ends = stored.indices.filter { $0 == stored.indices.last || stored[$0].typeAnnotation != nil || stored[$0].initializer != nil }
            let starts = [stored.startIndex] + ends.dropLast().map { stored.index(after: $0) }
            return zip(starts, ends).flatMap { start, end -> [Field] in
                let type = stored[end].typeAnnotation?.type
                return (start...end).compactMap { field(at: $0, annotatedBy: type) }
            }
        }
    }
}

extension PatternBindingSyntax {
    fileprivate var isStored: Bool {
        switch accessorBlock?.accessors {
        case nil: true
        case .accessors(let accessors): !accessors.isEmpty && accessors.allSatisfy { [.keyword(.willSet), .keyword(.didSet)].contains($0.accessorSpecifier.tokenKind) }
        case .getter: false
        }
    }
}

extension TokenSyntax {
    fileprivate var backingName: String {
        let name = unescaped
        let identifier = "_\(name)"
        return text == name || identifier.isValidSwiftIdentifier(for: .memberAccess) ? identifier : "`\(identifier)`"
    }
}

extension TypeSyntax { fileprivate var wrappedType: TypeSyntax { self.as(OptionalTypeSyntax.self)?.wrappedType ?? (name(in: "Swift") == "Optional" ? specialization : nil) ?? self } }
