internal import SwiftDiagnostics
internal import SwiftSyntax
internal import SwiftSyntaxMacros

// --- [MODELS] --------------------------------------------------------------------------

enum EnumMemberNode<Case> {
    case `case`(Case)
    case ifConfig(IfConfigDeclSyntax, [[EnumMemberNode<Case>]])
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array {
    func allCases<Case>() -> [Case] where Element == EnumMemberNode<Case> {
        flatMap { node -> [Case] in
            switch node {
                case .case(let entry): [entry]
                case .ifConfig(_, let clauses): clauses.flatMap { clause in clause.allCases() }
            }
        }
    }
}

func collectEnumMembers<Case>(
    in members: MemberBlockItemListSyntax,
    macro: String,
    enclosingCases: Set<String> = [],
    parseCase: (EnumCaseElementSyntax) -> (case: Case?, diagnostics: [Diagnostic]),
) -> (nodes: [EnumMemberNode<Case>], diagnostics: [Diagnostic], declared: Set<String>) {
    let initial = (
        seen: enclosingCases,
        declared: Set<String>(),
        nodes: [EnumMemberNode<Case>](),
        diagnostics: [Diagnostic](),
    )
    let result = members.reduce(into: initial) { state, member in
        switch member.decl.as(DeclSyntaxEnum.self) {
            case .enumCaseDecl(let caseDecl):
                for element in caseDecl.elements {
                    let rawName = unescape(element.name)
                    if !state.seen.insert(rawName).inserted {
                        state.diagnostics.append(Diagnostic(node: element.name, message: MacroExpansionErrorMessage("Duplicate or overloaded case '\(rawName)' is not supported by \(macro)")))
                    }
                    _ = state.declared.insert(rawName)
                    let parsed = parseCase(element)
                    state.diagnostics.append(contentsOf: parsed.diagnostics)
                    if let analyzed = parsed.case { state.nodes.append(.case(analyzed)) }
                }
            case .ifConfigDecl(let ifConfig):
                let clauses = ifConfig.clauses.map { clause -> (nodes: [EnumMemberNode<Case>], diagnostics: [Diagnostic], declared: Set<String>) in
                    switch clause.elements {
                        case .decls(let decls):
                            collectEnumMembers(in: decls, macro: macro, enclosingCases: state.seen, parseCase: parseCase)
                        default:
                            ([], [], [])
                    }
                }
                let branchCases = clauses.reduce(into: Set<String>()) { collected, clause in
                    collected.formUnion(clause.declared)
                }
                state.seen.formUnion(branchCases)
                state.declared.formUnion(branchCases)
                state.diagnostics.append(contentsOf: clauses.flatMap(\.diagnostics))
                state.nodes.append(.ifConfig(ifConfig, clauses.map(\.nodes)))
            default:
                break
        }
    }
    return (result.nodes, result.diagnostics, result.declared)
}

func buildSwitchCases<Case>(
    in nodes: [EnumMemberNode<Case>],
    transform: (Case) -> SwitchCaseSyntax,
) -> SwitchCaseListSyntax {
    let elements: [SwitchCaseListSyntax.Element] = nodes.map { node in
        switch node {
            case .case(let entry):
                .switchCase(transform(entry).with(\.trailingTrivia, .newline))
            case .ifConfig(let ifConfig, let clauses):
                .ifConfigDecl(
                    ifConfig.with(
                        \.clauses,
                        IfConfigClauseListSyntax(
                            ifConfig.clauses.enumerated().map { index, clause in
                                clause
                                    .with(\.poundKeyword, clause.poundKeyword.with(\.leadingTrivia, .newline))
                                    .with(\.elements, .switchCases(buildSwitchCases(in: clauses[index], transform: transform).with(\.leadingTrivia, .newline)))
                            }
                        ),
                    )
                    .with(\.poundEndif, ifConfig.poundEndif.with(\.leadingTrivia, .newline).with(\.trailingTrivia, .newline))
                )
        }
    }
    return SwitchCaseListSyntax(elements)
}
