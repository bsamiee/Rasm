internal import SwiftDiagnostics
internal import SwiftIfConfig
internal import SwiftSyntax
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

struct AnnotatedEnum {
    let declaration: EnumDeclSyntax
    let owner: (any DeclGroupSyntax)?
    let members: [ConditionalMember<DeclSyntax>]
    let access: DeclModifierListSyntax
    let genericNames: Set<String>

    var cases: [ConditionalMember<EnumCaseElementSyntax>] { members.flatMap { $0.projecting { $0.as(EnumCaseDeclSyntax.self).map { Array($0.elements) } ?? [] } } }
}

struct AnnotatedStruct {
    let declaration: StructDeclSyntax
    let owner: (any DeclGroupSyntax)?
    let members: [ConditionalMember<DeclSyntax>]
    let access: DeclModifierListSyntax
    let genericNames: Set<String>
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func requireAnnotatedEnum(macro: String, declaration: some DeclGroupSyntax, in context: some MacroExpansionContext) throws(DiagnosticsError) -> AnnotatedEnum {
    let target =
        switch declaration.as(EnumDeclSyntax.self) {
        case let target?: target
        case nil: throw DiagnosticsError(refusing: declaration, "\(macro) can only be attached to an enum")
        }
    let owners = context.lexicalContext.compactMap { $0.asProtocol((any DeclGroupSyntax).self) }
    let visibilityDiagnostics: [Diagnostic] =
        !owners.isEmpty && target.modifiers.contains { $0.name.tokenKind == .keyword(.private) }
        ? [Diagnostic(node: target, message: MacroExpansionErrorMessage("Nested \(macro) enums must be at least fileprivate"))] : []
    let parameters = target.genericParameterClause?.parameters ?? []
    let packDiagnostics = parameters.compactMap { parameter in
        parameter.specifier.map { _ in Diagnostic(node: parameter, message: MacroExpansionErrorMessage("\(macro) does not support parameter packs")) }
    }
    try validate(visibilityDiagnostics + packDiagnostics, in: context)

    let original = target.memberBlock.members
    let regions = try configuredRegions(in: original, context: context)
    let access = memberAccess(on: target, owner: owners.first)
    let outerParameters = owners.flatMap { $0.asProtocol((any WithGenericParametersSyntax).self)?.genericParameterClause?.parameters.map(\.name) ?? [] }
    let genericNames = Set((parameters.map(\.name) + outerParameters).map(unescape))
    return AnnotatedEnum(declaration: target, owner: owners.first, members: conditionalMembers(in: original, configured: regions), access: access, genericNames: genericNames)
}

func requireAnnotatedStruct(macro: String, declaration: some DeclGroupSyntax, in context: some MacroExpansionContext) throws(DiagnosticsError) -> AnnotatedStruct {
    let target =
        switch declaration.as(StructDeclSyntax.self) {
        case let target?: target
        case nil: throw DiagnosticsError(refusing: declaration, "\(macro) can only be attached to a struct")
        }
    let owners = context.lexicalContext.compactMap { $0.asProtocol((any DeclGroupSyntax).self) }
    let original = target.memberBlock.members
    let regions = try configuredRegions(in: original, context: context)
    let access = memberAccess(on: target, owner: owners.first)
    let parameters = target.genericParameterClause?.parameters ?? []
    let outerParameters = owners.flatMap { $0.asProtocol((any WithGenericParametersSyntax).self)?.genericParameterClause?.parameters.map(\.name) ?? [] }
    let genericNames = Set((parameters.map(\.name) + outerParameters).map(unescape))
    return AnnotatedStruct(declaration: target, owner: owners.first, members: conditionalMembers(in: original, configured: regions), access: access, genericNames: genericNames)
}

func configuredRegions(in members: MemberBlockItemListSyntax, context: some MacroExpansionContext) throws(DiagnosticsError) -> ConfiguredRegions? {
    try context.buildConfiguration.map { configuration throws(DiagnosticsError) in
        let configured = members.configuredRegions(in: configuration)
        try validate(configured.diagnostics, in: context)
        return configured
    }
}

func validate(_ diagnostics: [Diagnostic], in context: some MacroExpansionContext) throws(DiagnosticsError) {
    switch diagnostics.first(where: { $0.diagMessage.severity == .error }) {
    case .some: throw DiagnosticsError(diagnostics: diagnostics)
    case nil: diagnostics.forEach(context.diagnose)
    }
}

extension DiagnosticsError { init(refusing node: some SyntaxProtocol, _ text: String) { self.init(diagnostics: [Diagnostic(node: node, message: MacroExpansionErrorMessage(text))]) } }

func unescape(_ token: TokenSyntax) -> String { token.identifier?.name ?? token.trimmedDescription }

func nominalName(of type: TypeSyntax) -> String? {
    switch type.as(TypeSyntaxEnum.self) {
    case .identifierType(let identifier): unescape(identifier.name)
    case .memberType(let member): unescape(member.name)
    default: nil
    }
}

extension AttributeSyntax { func argument(named label: String) -> ExprSyntax? { arguments?.as(LabeledExprListSyntax.self)?.first { $0.label?.text == label }?.expression } }

func memberAccess(on declaration: some DeclGroupSyntax, owner: (any DeclGroupSyntax)?) -> DeclModifierListSyntax {
    let modifier = accessModifier(in: declaration.modifiers) ?? owner?.as(ExtensionDeclSyntax.self).flatMap { accessModifier(in: $0.modifiers) }
    return switch modifier {
    case let access? where [.keyword(.public), .keyword(.package)].contains(access.name.tokenKind): [access.trimmed]
    default: []
    }
}

private func accessModifier(in modifiers: DeclModifierListSyntax) -> DeclModifierSyntax? {
    modifiers.first { modifier in
        switch modifier.name.tokenKind {
        case .keyword(.public), .keyword(.package), .keyword(.internal), .keyword(.fileprivate), .keyword(.private): true
        default: false
        }
    }
}
