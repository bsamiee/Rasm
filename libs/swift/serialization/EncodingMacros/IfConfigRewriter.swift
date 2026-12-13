internal import SwiftDiagnostics
internal import SwiftIfConfig
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [MODELS] --------------------------------------------------------------------------

enum ConditionalMember<Value> {
    case member(Value)
    case branches(IfConfigDeclSyntax, [(clause: IfConfigClauseSyntax, members: [Self])])

    var unconditional: Value? {
        switch self {
        case .member(let value): value
        case .branches: nil
        }
    }

    var values: [Value] {
        switch self {
        case .member(let value): [value]
        case .branches(_, let clauses): clauses.flatMap { $0.members.flatMap(\.values) }
        }
    }

    func projecting<Result>(_ transform: (Value) -> [Result]) -> [ConditionalMember<Result>] {
        switch self {
        case .member(let value): return transform(value).map(ConditionalMember<Result>.member)
        case .branches(let conditional, let clauses):
            let selected = clauses.map { (clause: $0.clause, members: $0.members.flatMap { $0.projecting(transform) }) }
            return selected.allSatisfy(\.members.isEmpty) ? [] : [.branches(conditional, selected)]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func conditionalMembers(in members: MemberBlockItemListSyntax, configured regions: ConfiguredRegions?) -> [ConditionalMember<DeclSyntax>] {
    members.flatMap { member -> [ConditionalMember<DeclSyntax>] in
        switch (member.decl.as(IfConfigDeclSyntax.self), regions) {
        case (nil, _): return [.member(member.decl)]
        case (let conditional?, let configuration?):
            let active = configuration.activeClause(for: conditional)?.elements?.as(MemberBlockItemListSyntax.self)
            return active.map { conditionalMembers(in: $0, configured: regions) } ?? []
        case (let conditional?, nil):
            let branches = conditional.clauses.map { clause in (clause: clause, members: conditionalMembers(in: clause.elements?.as(MemberBlockItemListSyntax.self) ?? [], configured: nil)) }
            return [.branches(conditional, branches)]
        }
    }
}

func guaranteedTypes<Value>(in members: [ConditionalMember<Value>], projecting types: (Value) -> [TypeSyntax]) -> [TypeSyntax] {
    members.flatMap { member -> [TypeSyntax] in
        switch member {
        case .member(let value): return types(value)
        case .branches(_, let branches):
            switch (branches.last?.clause.poundKeyword.tokenKind, branches.first) {
            case (.some(.poundElse), let first?):
                let alternatives = branches.dropFirst().map { branch in Set(guaranteedTypes(in: branch.members, projecting: types).map(\.trimmedDescription)) }
                return guaranteedTypes(in: first.members, projecting: types).filter { type in
                    let spelling = type.trimmedDescription
                    return alternatives.allSatisfy { $0.contains(spelling) }
                }
            default: return []
            }
        }
    }
}

func collisionDiagnostics<Value>(in members: [ConditionalMember<Value>], keyedBy key: (Value) -> String, diagnose: (Value, String) -> Diagnostic) -> [Diagnostic] {
    func entries(in members: [ConditionalMember<Value>], path: [SyntaxIdentifier: SyntaxIdentifier]) -> [(value: Value, key: String, path: [SyntaxIdentifier: SyntaxIdentifier])] {
        members.flatMap { member in
            switch member {
            case .member(let value): [(value, key(value), path)]
            case .branches(let declaration, let branches): branches.flatMap { clause, contents in entries(in: contents, path: path.merging([declaration.id: clause.id]) { _, clause in clause }) }
            }
        }
    }
    let located = entries(in: members, path: [:])
    let occurrences = Dictionary(grouping: located.indices) { located[$0].key }
    return located.indices.compactMap { index in
        let current = located[index]
        let conflict = occurrences[current.key, default: []].prefix { $0 < index }.contains { earlier in
            located[earlier].path.allSatisfy { directive, clause in current.path[directive].map { $0 == clause } ?? true }
        }
        return conflict ? diagnose(current.value, current.key) : nil
    }
}

func buildSwitchCases<Value>(in members: [ConditionalMember<Value>], transform: (Value) -> SwitchCaseSyntax) -> SwitchCaseListSyntax {
    SwitchCaseListSyntax(
        members.map { member in
            switch member {
            case .member(let value): .switchCase(transform(value))
            case .branches(let conditional, let branches):
                .ifConfigDecl(
                    conditional.with(
                        \.clauses,
                        IfConfigClauseListSyntax(
                            branches.map { clause, contents in
                                let cases = buildSwitchCases(in: contents, transform: transform)
                                return clause.with(\.elements, .switchCases(cases.with(\.leadingTrivia, .newline)))
                            })))
            }
        })
}

func buildMemberDecls<Value>(in members: [ConditionalMember<Value>], transform: (Value) -> DeclSyntax) -> [DeclSyntax] {
    members.map { member in
        switch member {
        case .member(let value): transform(value)
        case .branches(let conditional, let branches):
            DeclSyntax(
                conditional.with(
                    \.clauses,
                    IfConfigClauseListSyntax(
                        branches.map { clause, contents in
                            let decls = MemberBlockItemListSyntax(buildMemberDecls(in: contents, transform: transform).map { MemberBlockItemSyntax(decl: $0) })
                            return clause.with(\.elements, .decls(decls.with(\.leadingTrivia, .newline)))
                        })))
        }
    }
}

func synthesize<Value>(_ declaration: DeclSyntax, unless overrides: [ConditionalMember<Value>]) -> DeclSyntax? {
    func absence(in members: [ConditionalMember<Value>]) -> ExprSyntax? {
        switch members.lazy.compactMap(\.unconditional).first {
        case .some: "false"
        case nil:
            members.reduce(Optional<ExprSyntax>.none) { accumulated, member in
                let condition: ExprSyntax =
                    switch member {
                    case .member: "false"
                    case .branches(let conditional, let branches):
                        branches.compactMap { clause, contents in
                            absence(in: contents).map { absent in
                                let preceding = conditional.clauses.prefix { $0.id != clause.id }.compactMap(\.condition)
                                let bypassed = preceding.map { condition in ExprSyntax("(\(condition.trimmed))") }
                                let all = bypassed + (clause.condition.map { [ExprSyntax("!(\($0.trimmed))")] } ?? [])
                                return all.reduce(absent) { left, right in "\(left) || \(right)" }
                            }
                        }.reduce(ExprSyntax("true")) { left, right in "(\(left)) && (\(right))" }
                    }
                return accumulated.map { "(\($0)) && (\(condition))" } ?? condition
            }
        }
    }
    return switch absence(in: overrides) {
    case nil: declaration
    case let condition? where condition.as(BooleanLiteralExprSyntax.self)?.literal.tokenKind == .keyword(.false): nil
    case let condition?:
        DeclSyntax(
            IfConfigDeclSyntax(
                clauses: [
                    IfConfigClauseSyntax(
                        poundKeyword: .poundIfToken(trailingTrivia: .space), condition: condition.with(\.trailingTrivia, .newline), elements: .decls(MemberBlockItemListSyntax { declaration }))
                ], poundEndif: .poundEndifToken(leadingTrivia: .newline)))
    }
}
