internal import SwiftDiagnostics
internal import SwiftIfConfig
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

struct AnnotatedEnum {
    struct Case {
        let syntax: EnumCaseElementSyntax
        let parameters: [(label: String?, type: TypeSyntax, binding: String)]

        var name: String { unescape(syntax.name) }
        var keys: [String] { parameters.compactMap(\.label) }
        var pattern: String { ".\(syntax.name.trimmed)" + (parameters.isEmpty ? "" : "(\(parameters.map { "let \($0.binding)" }.joined(separator: ", ")))") }
    }

    let name: String
    let access: String
    let cases: [Case]
    let properties: Set<String>
    let genericNames: [String]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AnnotatedEnum {
    init(_ declaration: some DeclGroupSyntax, annotatedBy attribute: AttributeSyntax, in context: some MacroExpansionContext) throws(DiagnosticsError) {
        let isHidden = context.lexicalContext.contains { $0.asProtocol((any DeclGroupSyntax).self) != nil } && declaration.modifiers.contains { $0.name.tokenKind == .keyword(.private) }
        let target: EnumDeclSyntax =
            switch (declaration.as(EnumDeclSyntax.self), isHidden) {
            case (let target?, false): target
            case (nil, _): throw DiagnosticsError(diagnostics: [Diagnostic(at: declaration, "@\(attribute.attributeName.trimmedDescription) can only be attached to an enum")])
            case (.some, true): throw DiagnosticsError(diagnostics: [Diagnostic(at: declaration, "A nested enum with @\(attribute.attributeName.trimmedDescription) must be at least fileprivate")])
            }
        let access = ([declaration.modifiers] + context.lexicalContext.compactMap { $0.as(ExtensionDeclSyntax.self)?.modifiers }.prefix(1)).lazy.compactMap { modifiers in
            modifiers.first { [.keyword(.public), .keyword(.package), .keyword(.internal), .keyword(.fileprivate), .keyword(.private)].contains($0.name.tokenKind) }
        }.first
        let members = context.buildConfiguration.map { declaration.memberBlock.members.removingInactive(in: $0).result } ?? Syntax(declaration.memberBlock.members)
        let active = members.as(MemberBlockItemListSyntax.self)?.map(\.decl) ?? []
        self.init(
            name: unescape(target.name), access: access.map { [.keyword(.public), .keyword(.package)].contains($0.name.tokenKind) ? "\($0.trimmed) " : "" } ?? "",
            cases: active.compactMap { $0.as(EnumCaseDeclSyntax.self) }.flatMap(\.elements).map { element in
                Case(
                    syntax: element,
                    parameters: element.parameterClause.map(\.parameters).map(Array.init)?.map { parameter in
                        (parameter.firstName.flatMap { $0.tokenKind == .wildcard ? nil : unescape($0) }, parameter.type.trimmed, context.makeUniqueName("value").text)
                    } ?? [])
            }, properties: Set(active.compactMap { $0.as(VariableDeclSyntax.self) }.flatMap(\.bindings).compactMap { $0.pattern.as(IdentifierPatternSyntax.self).map { unescape($0.identifier) } }),
            genericNames: target.genericParameterClause?.parameters.map { unescape($0.name) } ?? [])
    }

    func bounds(to requirement: String) -> String {
        let named = Set(cases.flatMap(\.parameters).flatMap { $0.type.tokens(viewMode: .sourceAccurate).map(unescape) })
        let bound = genericNames.filter(named.contains).map { "\($0): \(requirement)" }
        return bound.isEmpty ? "" : " where \(bound.joined(separator: ", "))"
    }
}

extension Diagnostic { init(at node: some SyntaxProtocol, _ text: String) { self.init(node: node, message: MacroExpansionErrorMessage(text)) } }

func unescape(_ token: TokenSyntax) -> String { token.identifier?.name ?? token.trimmedDescription }

func extensionDeclaration(of type: some TypeSyntaxProtocol, conformingTo protocols: [String], bounds: String = "", _ members: [String]) -> [ExtensionDeclSyntax] {
    let inheritance = protocols.isEmpty ? "" : ": \(protocols.joined(separator: ", "))"
    let declaration: DeclSyntax = "nonisolated extension \(type.trimmed)\(raw: inheritance)\(raw: bounds) {\n\(raw: members.joined(separator: "\n\n"))\n}"
    return [declaration.as(ExtensionDeclSyntax.self)].compactMap(\.self)
}
