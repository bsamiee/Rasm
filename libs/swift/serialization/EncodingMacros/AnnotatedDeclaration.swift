internal import SwiftDiagnostics
internal import SwiftIfConfig
internal import SwiftSyntax
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

struct AnnotatedDeclaration<Target: DeclGroupSyntax> {
    let attribute: AttributeSyntax
    let type: TypeSyntax
    let access: String
    let availability: AttributeListSyntax
    let target: Target
    let parameters: [TokenSyntax]
    let members: [DeclSyntax]
    let stated: Set<CodingDirection>
    let context: any MacroExpansionContext

    var name: String { Syntax(type).nominalName }

    init(_ declaration: some DeclGroupSyntax, named type: some TypeSyntaxProtocol, annotatedBy attribute: AttributeSyntax, in context: some MacroExpansionContext) throws(DiagnosticsError) {
        let owners = context.lexicalContext.compactMap { $0.asProtocol((any DeclGroupSyntax).self) }
        let scopes: [any DeclGroupSyntax] = [declaration] + owners
        let hidden = scopes.dropLast().lazy.compactMap { scope -> TokenSyntax? in scope.modifiers.visibility }.first { $0.tokenKind == .keyword(.private) }
        var macro: String { "@\(attribute.attributeName.trimmedDescription)" }
        let kind = Target.self == StructDeclSyntax.self ? "a struct" : "an enum"
        target =
            switch (declaration.as(Target.self), hidden) {
            case (nil, _): throw DiagnosticsError(.invalidDeclaration, at: attribute.atSign, "\(macro) can only be attached to \(kind)")
            case (.some, let modifier?):
                throw DiagnosticsError(.nestedPrivate, at: context.location(of: modifier) == nil ? attribute.atSign : modifier, "\(macro) on a nested type needs at least fileprivate access")
            case (let target?, nil): target
            }
        let visibility = declaration.modifiers.visibility ?? owners.first?.as(ExtensionDeclSyntax.self)?.modifiers.visibility
        access =
            switch visibility?.tokenKind {
            case .keyword(.public)?: "public "
            case .keyword(.package)?: "package "
            default: ""
            }
        parameters = scopes.reversed().flatMap { scope -> [TokenSyntax] in
            let clause = scope.asProtocol((any WithGenericParametersSyntax).self)?.genericParameterClause
            return clause?.parameters.compactMap { $0.specifier == nil ? $0.name.trimmed : nil } ?? []
        }
        availability = AttributeListSyntax(
            try context.active(declaration.attributes).compactMap { element in
                element.as(AttributeSyntax.self).flatMap { $0.arguments?.is(AvailabilityArgumentListSyntax.self) == true ? .attribute($0.trimmed) : nil }
            })
        members = try context.active(declaration.memberBlock.members).map(\.decl)
        stated = Set(members.lazy.compactMap(\.codingWitness))
        (self.attribute, self.type, self.context) = (attribute, TypeSyntax(type), context)
    }
}

struct CodingDiagnostic: DiagnosticMessage {
    enum ID: String { case invalidDeclaration, nestedPrivate, missingConfiguration, invalidAttribute, invalidTag, invalidCasing, duplicateTag, duplicateKey, anonymousDefault, unsupportedPattern }

    let id: ID
    let message: String

    var diagnosticID: MessageID { MessageID(domain: "EncodingMacros", id: id.rawValue) }
    var severity: DiagnosticSeverity { .error }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DIAGNOSTICS] ---------------------------------------------------------------------

extension Diagnostic {
    init(_ id: CodingDiagnostic.ID, at node: some SyntaxProtocol, _ message: String, notes: [Note] = []) { self.init(node: node, message: CodingDiagnostic(id: id, message: message), notes: notes) }
}

extension DiagnosticsError { init(_ id: CodingDiagnostic.ID, at node: some SyntaxProtocol, _ message: String) { self.init(diagnostics: [Diagnostic(id, at: node, message)]) } }

// --- [CONDITIONS] ----------------------------------------------------------------------

extension MacroExpansionContext {
    func report(_ diagnostics: [Diagnostic]) throws(DiagnosticsError) {
        switch diagnostics.first(where: { $0.diagMessage.severity == .error }) {
        case .some: throw DiagnosticsError(diagnostics: diagnostics)
        case nil: diagnostics.forEach(diagnose)
        }
    }

    func active<List: SyntaxCollection>(_ nodes: List) throws(DiagnosticsError) -> [List.Element] {
        let selections = try nodes.map { node throws(DiagnosticsError) -> [List.Element] in
            let directive = node.as(MemberBlockItemSyntax.self)?.decl.as(IfConfigDeclSyntax.self) ?? node.as(IfConfigDeclSyntax.self)
            return switch directive {
            case nil: [node]
            case let directive?: try active(selected(List.self, of: directive))
            }
        }
        return selections.flatMap(\.self)
    }

    private func selected<List: SyntaxCollection>(_: List.Type, of directive: IfConfigDeclSyntax) throws(DiagnosticsError) -> List {
        let configuration =
            switch buildConfiguration {
            case let configuration?: configuration
            case nil: throw DiagnosticsError(.missingConfiguration, at: directive.keyword, "Conditional declarations require a build configuration")
            }
        let (clause, diagnostics) = directive.activeClause(in: configuration)
        try report(diagnostics.map { location(of: $0.node) == nil ? directive.anchoring($0) : $0 })
        return clause?.elements.flatMap { List($0) } ?? []
    }
}

extension IfConfigDeclSyntax {
    fileprivate var keyword: Syntax { clauses.first.map { Syntax($0.poundKeyword) } ?? Syntax(self) }

    fileprivate func anchoring(_ diagnostic: Diagnostic) -> Diagnostic {
        func original(_ node: Syntax) -> Syntax? {
            let range = node.trimmedRange
            return token(at: range.lowerBound)?.ancestorOrSelf { $0.trimmedRange == range ? $0 : nil }
        }
        let highlights = diagnostic.highlights.compactMap(original)
        let notes = diagnostic.notes.compactMap { note in original(note.node).map { Note(node: $0, position: note.position, message: note.noteMessage) } }
        let fixes = diagnostic.fixIts.map { fix in FixIt(message: fix.message, changes: fix.edits.map { .replaceText(range: $0.range, with: $0.replacement, in: Syntax(self)) }) }
        return Diagnostic(node: keyword, message: diagnostic.diagMessage, highlights: highlights.isEmpty ? nil : highlights, notes: notes, fixIts: fixes)
    }
}

// --- [NAMES] ---------------------------------------------------------------------------

extension TokenSyntax { var unescaped: String { identifier?.name ?? text } }

extension Syntax {
    fileprivate var nominalName: String {
        switch kind {
        case .genericArgumentClause: ""
        case .token: self.as(TokenSyntax.self)?.unescaped ?? ""
        default: children(viewMode: .sourceAccurate).map(\.nominalName).joined()
        }
    }
}

extension SyntaxProtocol {
    func name(in module: String) -> String? {
        switch Syntax(self).as(SyntaxEnum.self) {
        case .identifierType(let type) where (type.moduleSelector?.moduleName.unescaped ?? module) == module: type.name.unescaped
        case .memberType(let type) where type.moduleSelector == nil:
            type.baseType.as(IdentifierTypeSyntax.self).flatMap { $0.moduleSelector == nil && $0.genericArgumentClause == nil && $0.name.unescaped == module ? type.name.unescaped : nil }
        case .declReferenceExpr(let reference) where reference.argumentNames == nil && (reference.moduleSelector?.moduleName.unescaped ?? module) == module: reference.baseName.unescaped
        case .memberAccessExpr(let member) where member.declName.argumentNames == nil && member.declName.moduleSelector == nil:
            member.base?.as(DeclReferenceExprSyntax.self).flatMap { $0.moduleSelector == nil && $0.argumentNames == nil && $0.baseName.unescaped == module ? member.declName.baseName.unescaped : nil }
        default: nil
        }
    }
}

// --- [MODIFIERS] -----------------------------------------------------------------------

extension DeclModifierListSyntax {
    fileprivate var visibility: TokenSyntax? {
        let levels: [TokenKind] = [.keyword(.public), .keyword(.package), .keyword(.internal), .keyword(.fileprivate), .keyword(.private)]
        return first { levels.contains($0.name.tokenKind) }?.name
    }

    func contains(anyOf keywords: Keyword...) -> Bool { contains { modifier in keywords.contains { modifier.name.tokenKind == .keyword($0) } } }
}
