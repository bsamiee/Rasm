internal import SwiftBasicFormat
internal import SwiftSyntax
internal import SwiftSyntaxBuilder

// --- [OPERATIONS] ----------------------------------------------------------------------

func whereClause(for types: [TypeSyntax], conformingTo protocolType: TypeSyntax, on target: AnnotatedEnum) -> GenericWhereClauseSyntax? {
    switch target.genericNames.first {
    case nil: return nil
    case .some:
        let members = target.members.flatMap(\.values)
        let aliases = Dictionary(grouping: members.compactMap { $0.as(TypeAliasDeclSyntax.self) }) { unescape($0.name) }
        let localTypes = members.compactMap { member in member.asProtocol((any DeclGroupSyntax).self).flatMap { $0.asProtocol((any NamedDeclSyntax).self) }.map { unescape($0.name) } }
        let dependentNames = target.genericNames.union(localTypes)
        let recursiveNames = Set(["Self", unescape(target.declaration.name)])
        let spellings = types.map(\.trimmedDescription)
        let payloads = types.enumerated().filter { index, type in
            !spellings[..<index].contains(spellings[index]) && references(type, names: dependentNames, aliases: aliases) && !references(type, names: recursiveNames, aliases: aliases)
        }.map(\.element.trimmed)
        return payloads.isEmpty
            ? nil
            : GenericWhereClauseSyntax(
                requirements: GenericRequirementListSyntax {
                    payloads.map { GenericRequirementSyntax(requirement: .conformanceRequirement(ConformanceRequirementSyntax(leftType: $0, rightType: protocolType))) }
                })
    }
}

private func references(_ node: some SyntaxProtocol, names: Set<String>, aliases: [String: [TypeAliasDeclSyntax]], visited: Set<String> = []) -> Bool {
    let reference = node.as(TypeSyntax.self).flatMap(nominalName)
    let matched =
        reference.map { name in
            names.contains(name)
                || (!visited.contains(name) && aliases[name, default: []].contains { alias in references(alias.initializer.value, names: names, aliases: aliases, visited: visited.union([name])) })
        } ?? false
    return matched || node.children(viewMode: .sourceAccurate).contains { references($0, names: names, aliases: aliases, visited: visited) }
}

func extensionDeclaration(
    of type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax], whereClause: GenericWhereClauseSyntax? = nil, @MemberBlockItemListBuilder members: () -> MemberBlockItemListSyntax
) -> ExtensionDeclSyntax {
    ExtensionDeclSyntax(
        modifiers: [DeclModifierSyntax(name: .keyword(.nonisolated))], extendedType: type.trimmed,
        inheritanceClause: protocols.isEmpty ? nil : InheritanceClauseSyntax(inheritedTypes: InheritedTypeListSyntax { protocols.map { InheritedTypeSyntax(type: $0.trimmed) } }),
        genericWhereClause: whereClause, memberBlock: MemberBlockSyntax(members: members()))
}

func enumCaseExpression(_ name: TokenSyntax, arguments: LabeledExprListSyntax) -> ExprSyntax {
    let member = MemberAccessExprSyntax(declName: DeclReferenceExprSyntax(baseName: name.trimmed))
    return arguments.isEmpty ? ExprSyntax(member) : ExprSyntax(FunctionCallExprSyntax(calledExpression: member, leftParen: .leftParenToken(), arguments: arguments, rightParen: .rightParenToken()))
}

func enumCasePattern(_ name: TokenSyntax, binding patterns: [PatternSyntax]) -> PatternSyntax {
    let arguments = LabeledExprListSyntax { patterns.map { LabeledExprSyntax(expression: PatternExprSyntax(pattern: $0)) } }
    let member = ExpressionPatternSyntax(expression: enumCaseExpression(name, arguments: arguments))
    return patterns.isEmpty ? PatternSyntax(member) : PatternSyntax(ValueBindingPatternSyntax(bindingSpecifier: .keyword(.let), pattern: member))
}

func switchExpression(_ subject: some ExprSyntaxProtocol, cases: SwitchCaseListSyntax) -> SwitchExprSyntax { SwitchExprSyntax(subject: subject, cases: cases).formatted().cast(SwitchExprSyntax.self) }

func switchCase<Pattern: PatternSyntaxProtocol>(_ pattern: Pattern, @CodeBlockItemListBuilder body: () -> CodeBlockItemListSyntax) -> SwitchCaseSyntax {
    SwitchCaseSyntax(label: .case(SwitchCaseLabelSyntax(caseItems: [SwitchCaseItemSyntax(pattern: pattern)])), statements: body())
}
