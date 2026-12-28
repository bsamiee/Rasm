internal import SwiftDiagnostics
internal import SwiftIfConfig
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

struct AnnotatedEnum {
    struct Case {
        let syntax: EnumCaseElementSyntax
        let parameters: [(key: String?, label: String?, type: TypeSyntax, binding: String, standard: ExprSyntax?)]

        var name: String { unescape(syntax.name) }
        var keys: [String] { parameters.compactMap(\.key) }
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
        let (target, access, active) = try declaration.members(as: EnumDeclSyntax.self, kind: "an enum", annotatedBy: attribute, in: context)
        let cases = active.all(EnumCaseDeclSyntax.self).flatMap(\.elements).map { element -> Case in
            let parameters = element.parameterClause?.parameters ?? []
            func named(_ name: TokenSyntax?) -> String? { name.flatMap { $0.tokenKind == .wildcard ? nil : unescape($0) } }
            let isPositional = parameters.count { named($0.firstName) == nil && named($0.secondName) == nil } > 1
            return Case(
                syntax: element,
                parameters: parameters.enumerated().map { position, parameter in
                    let label = named(parameter.firstName)
                    let key = label ?? named(parameter.secondName) ?? (isPositional ? "_\(position)" : nil)
                    return (key, label, parameter.type.trimmed, context.makeUniqueName("value").text, parameter.defaultValue?.value.trimmed)
                })
        }
        let patterns = active.all(VariableDeclSyntax.self).flatMap(\.bindings).compactMap { $0.pattern.as(IdentifierPatternSyntax.self) }
        self.init(
            name: unescape(target.name), access: access, cases: cases, properties: Set(patterns.map { unescape($0.identifier) }),
            genericNames: target.genericParameterClause?.parameters.map { unescape($0.name) } ?? [])
    }

    func bounds(to requirement: String) -> String { genericBounds(on: genericNames, namedIn: cases.flatMap(\.parameters).map(\.type), to: requirement) }
}

extension DeclGroupSyntax {
    func members<Target: DeclGroupSyntax>(
        as _: Target.Type, kind: String, annotatedBy attribute: AttributeSyntax, in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> (target: Target, access: String, active: [DeclSyntax]) {
        let isHidden = context.lexicalContext.contains { $0.asProtocol((any DeclGroupSyntax).self) != nil } && modifiers.contains { $0.name.tokenKind == .keyword(.private) }
        let target: Target =
            switch (self.as(Target.self), isHidden) {
            case (let target?, false): target
            case (nil, _): throw DiagnosticsError(diagnostics: [Diagnostic(at: self, "@\(attribute.attributeName.trimmedDescription) can only be attached to \(kind)")])
            case (.some, true): throw DiagnosticsError(diagnostics: [Diagnostic(at: self, "@\(attribute.attributeName.trimmedDescription) on a nested type needs at least fileprivate access")])
            }
        let enclosing = context.lexicalContext.lazy.compactMap { $0.as(ExtensionDeclSyntax.self)?.modifiers }.first
        let access = [modifiers, enclosing].lazy.compactMap { modifiers in
            modifiers?.first { [.keyword(.public), .keyword(.package), .keyword(.internal), .keyword(.fileprivate), .keyword(.private)].contains($0.name.tokenKind) }
        }.first
        let members = context.buildConfiguration.map { memberBlock.members.removingInactive(in: $0).result } ?? Syntax(memberBlock.members)
        return (target, access.map { [.keyword(.public), .keyword(.package)].contains($0.name.tokenKind) ? "\($0.trimmed) " : "" } ?? "", members.as(MemberBlockItemListSyntax.self)?.map(\.decl) ?? [])
    }
}

extension [DeclSyntax] { func all<Declaration: DeclSyntaxProtocol>(_: Declaration.Type) -> [Declaration] { compactMap { $0.as(Declaration.self) } } }

extension Diagnostic { init(at node: some SyntaxProtocol, _ text: String) { self.init(node: node, message: MacroExpansionErrorMessage(text)) } }

func genericBounds(on names: [String], namedIn types: [TypeSyntax], to requirement: String) -> String {
    let named = Set(types.flatMap { $0.tokens(viewMode: .sourceAccurate).map(unescape) })
    let bound = names.filter(named.contains).map { "\($0): \(requirement)" }
    return bound.isEmpty ? "" : " where \(bound.joined(separator: ", "))"
}

func literal(_ text: String) -> String { StringLiteralExprSyntax(content: text).description }

func unescape(_ token: TokenSyntax) -> String { token.identifier?.name ?? token.trimmedDescription }

func extensionDeclaration(
    of type: some TypeSyntaxProtocol, attachedTo declaration: some DeclGroupSyntax, conformingTo protocols: [String], bounds: String = "", _ members: [String]
) -> [ExtensionDeclSyntax] {
    let attributes = declaration.attributes.compactMap { $0.as(AttributeSyntax.self) }
    let availability: [String] = attributes.filter { $0.attributeName.trimmedDescription == "available" }.map { "\($0.trimmed)\n" }
    let inheritance = protocols.isEmpty ? "" : ": \(protocols.joined(separator: ", "))"
    let declaration: DeclSyntax = "\(raw: availability.joined())nonisolated extension \(type.trimmed)\(raw: inheritance)\(raw: bounds) {\n\(raw: members.joined(separator: "\n\n"))\n}"
    return [declaration.as(ExtensionDeclSyntax.self)].compactMap(\.self)
}
