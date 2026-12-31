internal import SwiftDiagnostics
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

private struct Field {
    let name: TokenSyntax
    let type: TypeSyntax?
    let isSeconds: Bool
    let isInitialized: Bool

    var storage: String { isSeconds ? "_\(name.unescaped)" : name.text }

    func assignment(from container: TokenSyntax, forKey key: String) -> String {
        let wrapper: String? = isSeconds ? type.map { "Encoding::Seconds<\($0.trimmed)>.self, " } : nil
        return "self.\(storage) = try \(container).decode(\(wrapper ?? "")forKey: \(key))"
    }
}

struct DefaultedCodableMacro: ConformanceMacro {
    static func conformances(of declaration: AnnotatedDeclaration<StructDeclSyntax>) throws(DiagnosticsError) -> [Conformance] {
        let context = declaration.context
        let isCoded = [CodingDirection.decode, .encode].contains { !declaration.stated.contains($0.witness) }
        let variables = try (isCoded ? declaration.members : []).compactMap { $0.as(VariableDeclSyntax.self) }.map { variable throws(DiagnosticsError) in try variable.fields(in: context) }
        let stated = declaration.members.first { $0.asProtocol((any NamedDeclSyntax).self)?.name.unescaped == "CodingKeys" }
        let keys = try stated?.as(EnumDeclSyntax.self).map { keys throws(DiagnosticsError) -> [String: String] in
            let cases = try context.active(keys.memberBlock.members).map(\.decl).cases
            return Dictionary(cases.map { entry in (entry.name.unescaped, ".\(entry.name.text)") }) { first, _ in first }
        }
        func key(of name: TokenSyntax) -> String? {
            switch keys {
            case let keys?: keys[name.unescaped]
            case nil: ".\(name.text)"
            }
        }
        let fields = variables.flatMap(\.self).compactMap { field in key(of: field.name).map { (field: field, key: $0) } }
        let types = fields.compactMap { field, _ -> (type: TypeSyntax, requirement: String?)? in field.type.map { ($0, field.isSeconds ? "Encoding::SecondsCodable" : nil) } }
        let cases = fields.map { field, _ in "\ncase \(field.name.text)" }.joined()
        let reader = declaration.coding(.decode, types, keyedBy: "CodingKeys") { _, container in
            let reads = fields.map { field, key in (text: field.assignment(from: container, forKey: key), key: key, isOverride: field.isInitialized) }
            return reads.filter { !$0.isOverride }.map(\.text) + reads.filter(\.isOverride).map { "if \(container).contains(\($0.key)) { \($0.text) }" }
        }
        let writer = declaration.coding(.encode, types, keyedBy: "CodingKeys") { _, container in fields.map { field, key in "try \(container).encode(self.\(field.storage), forKey: \(key))" } }
        return [Conformance(type: nil, members: stated == nil && isCoded ? ["private enum CodingKeys: Swift::CodingKey {\(raw: cases)\n}"] : []), reader, writer]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VariableDeclSyntax {
    fileprivate func fields(in context: some MacroExpansionContext) throws(DiagnosticsError) -> [Field] {
        let isInstance = !modifiers.contains(anyOf: .static, .class, .lazy)
        let isConstant = bindingSpecifier.tokenKind == .keyword(.let)
        let stored = bindings.indices.filter { index in isInstance && bindings[index].isStored && !(isConstant && bindings[index].initializer != nil) }
        let unnamed = stored.map { bindings[$0].pattern }.filter { !$0.is(IdentifierPatternSyntax.self) }
        try context.report(unnamed.map { Diagnostic(.unsupportedPattern, at: $0, "Each field needs a name of its own") })
        let wrappers = try context.active(attributes).compactMap { $0.as(AttributeSyntax.self) }
        let isWrapped = wrappers.contains { wrapper in wrapper.arguments?.as(LabeledExprListSyntax.self)?.contains { $0.label?.unescaped == "wrappedValue" } == true }
        let seconds = wrappers.first { $0.attributeName.names("Seconds", in: "Encoding") }?.attributeName
        let clauses = seconds?.children(viewMode: .sourceAccurate).compactMap { $0.as(GenericArgumentClauseSyntax.self) } ?? []
        let specialization = clauses.first?.arguments.first?.argument.as(TypeSyntax.self)
        return stored.compactMap { index in
            let binding = bindings[index]
            let next = bindings[index...].first { $0.typeAnnotation != nil || $0.initializer != nil }
            let type = binding.typeAnnotation ?? (next?.initializer == nil ? next?.typeAnnotation : nil)
            return binding.pattern.as(IdentifierPatternSyntax.self).map { pattern in
                Field(name: pattern.identifier.trimmed, type: specialization ?? type?.type, isSeconds: seconds != nil, isInitialized: isWrapped || binding.initializer != nil)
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
