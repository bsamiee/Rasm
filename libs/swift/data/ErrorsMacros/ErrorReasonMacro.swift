import MacroSupport
import SwiftDiagnostics
public import SwiftSyntax
import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [MODELS] --------------------------------------------------------------------------

private struct ReasonCase {
    let pattern: String
    let label: String
    let words: String
    let parameterTypes: [TypeSyntax]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct ErrorReasonMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of _: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext,
    ) throws -> [ExtensionDeclSyntax] {
        let analysis = try requireAnnotatedEnum(macro: "@ErrorReason", declaration: declaration, in: context)
        let collected = collectEnumMembers(in: analysis.enumDecl.memberBlock.members, macro: "@ErrorReason", parseCase: parseCase)
        guard collected.diagnostics.isEmpty else { throw DiagnosticsError(diagnostics: collected.diagnostics) }

        let allTypes = allParameterTypes(in: collected.nodes)
        let usedGenerics = usedGenericParameters(in: allTypes, declared: analysis.genericNames)
        let sendableProtocols = protocols.filter(isSendableProtocol)
        let valueProtocols = protocols.filter { proto in !isSendableProtocol(proto) }

        let wireBody = switchExpression(
            subject: ExprSyntax("self"),
            cases: buildSwitchCases(in: collected.nodes) { entry in wireSwitchCase(for: entry, in: context) },
        )
        let underlyingBody = switchExpression(
            subject: ExprSyntax("self"),
            cases: buildSwitchCases(in: collected.nodes) { entry in underlyingSwitchCase(for: entry, in: context) },
        )
        let body = """
                \(analysis.acl)var wireCase: (label: Swift::String, words: Swift::String, values: [Swift::String]) {
                    \(wireBody)
                }
                \(analysis.acl)var underlyingErrors: [any Swift::Error] {
                    \(underlyingBody)
                }
            """
        let equatableConstraint = whereClause(for: usedGenerics, conformances: ["Swift::Equatable"])
        let sendableConstraint = whereClause(for: usedGenerics, conformances: ["Swift::Sendable"])
        let mainExtension = try extensionDeclaration(
            of: type,
            conformingTo: valueProtocols,
            whereClause: equatableConstraint,
            body: body,
        )
        let sendableExtension: [ExtensionDeclSyntax] =
            sendableProtocols.isEmpty
            ? []
            : [try extensionDeclaration(of: type, conformingTo: sendableProtocols, whereClause: sendableConstraint, body: "")]
        return [mainExtension] + sendableExtension
    }

    private static func isSendableProtocol(_ protocolType: TypeSyntax) -> Bool {
        switch protocolType.as(TypeSyntaxEnum.self) {
            case .identifierType(let id): id.name.text == "Sendable"
            case .memberType(let member): member.name.text == "Sendable"
            default: false
        }
    }

    private static func parseCase(_ element: EnumCaseElementSyntax) -> (case: ReasonCase?, diagnostics: [Diagnostic]) {
        let label = unescape(element.name)
        let types = (element.parameterClause?.parameters ?? []).map(\.type)
        return (
            ReasonCase(
                pattern: element.name.trimmedDescription,
                label: label,
                words: camelToWords(label),
                parameterTypes: types,
            ),
            [],
        )
    }

    private static func allParameterTypes(in nodes: [EnumMemberNode<ReasonCase>]) -> [TypeSyntax] {
        nodes.flatMap { node -> [TypeSyntax] in
            switch node {
                case .case(let entry): entry.parameterTypes
                case .ifConfig(_, let clauses): clauses.flatMap { clause in allParameterTypes(in: clause) }
            }
        }
    }

    private static func expandBindings(
        for types: [TypeSyntax],
        in context: some MacroExpansionContext,
    ) -> (patterns: [String], destructuring: [String], leaves: [String]) {
        let expanded = types.map { type -> (pattern: String, destructuring: [String], leaves: [String]) in
            let token = context.makeUniqueName("value").trimmedDescription
            let tuple = expandValue(token: token, type: type, in: context)
            return (pattern: "let \(token)", destructuring: tuple.destructuring, leaves: tuple.leaves)
        }
        return (
            patterns: expanded.map(\.pattern),
            destructuring: expanded.flatMap(\.destructuring),
            leaves: expanded.flatMap(\.leaves),
        )
    }

    private static func expandValue(
        token: String,
        type: TypeSyntax,
        in context: some MacroExpansionContext,
    ) -> (destructuring: [String], leaves: [String]) {
        switch type.as(TypeSyntaxEnum.self) {
            case .tupleType(let tuple) where tuple.elements.count >= 2:
                let parts = tuple.elements.map { element -> (name: String, destructuring: [String], leaves: [String]) in
                    let child = context.makeUniqueName("part").trimmedDescription
                    let nested = expandValue(token: child, type: element.type, in: context)
                    return (name: child, destructuring: nested.destructuring, leaves: nested.leaves)
                }
                let line = "let (\(parts.map(\.name).joined(separator: ", "))) = \(token)"
                return ([line] + parts.flatMap(\.destructuring), parts.flatMap(\.leaves))
            default:
                return ([], [token])
        }
    }

    private static func wireSwitchCase(for entry: ReasonCase, in context: some MacroExpansionContext) -> SwitchCaseSyntax {
        guard !entry.parameterTypes.isEmpty else {
            return SwitchCaseSyntax("case .\(raw: entry.pattern): (\(literal: entry.label), \(literal: entry.words), [])")
        }
        let expanded = expandBindings(for: entry.parameterTypes, in: context)
        let formatted = expanded.leaves.map { leaf in "Errors::formatErrorFact(\(leaf))" }.joined(separator: ", ")
        let resultExpr = "(\(ExprSyntax(literal: entry.label)), \(ExprSyntax(literal: entry.words)), [\(formatted)].compactMap(\\.self))"
        guard !expanded.destructuring.isEmpty else {
            return SwitchCaseSyntax("case .\(raw: entry.pattern)(\(raw: expanded.patterns.joined(separator: ", "))): \(raw: resultExpr)")
        }
        return SwitchCaseSyntax(
            """
            case .\(raw: entry.pattern)(\(raw: expanded.patterns.joined(separator: ", "))):
                \(raw: expanded.destructuring.joined(separator: "\n    "))
                return \(raw: resultExpr)
            """
        )
    }

    private static func underlyingSwitchCase(for entry: ReasonCase, in context: some MacroExpansionContext) -> SwitchCaseSyntax {
        guard !entry.parameterTypes.isEmpty else {
            return SwitchCaseSyntax("case .\(raw: entry.pattern): []")
        }
        let expanded = expandBindings(for: entry.parameterTypes, in: context)
        let extracted =
            expanded.leaves.count == 1
            ? "Errors::extractUnderlyingErrors(\(expanded.leaves[0]))"
            : "[\(expanded.leaves.map { leaf in "Errors::extractUnderlyingErrors(\(leaf))" }.joined(separator: ", "))].flatMap(\\.self)"
        guard !expanded.destructuring.isEmpty else {
            return SwitchCaseSyntax("case .\(raw: entry.pattern)(\(raw: expanded.patterns.joined(separator: ", "))): \(raw: extracted)")
        }
        return SwitchCaseSyntax(
            """
            case .\(raw: entry.pattern)(\(raw: expanded.patterns.joined(separator: ", "))):
                \(raw: expanded.destructuring.joined(separator: "\n    "))
                return \(raw: extracted)
            """
        )
    }

    private static func camelToWords(_ label: String) -> String {
        enum Kind { case upper, lower, number, other }
        func kind(of scalar: Unicode.Scalar) -> Kind {
            switch scalar.properties.generalCategory {
                case .uppercaseLetter, .titlecaseLetter: .upper
                case .lowercaseLetter, .modifierLetter, .otherLetter: .lower
                case .decimalNumber, .letterNumber, .otherNumber: .number
                default: .other
            }
        }
        func isMark(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.properties.generalCategory {
                case .nonspacingMark, .spacingMark, .enclosingMark: true
                default: false
            }
        }
        let clusters = label.unicodeScalars.reduce(into: [(text: String, kind: Kind)]()) { result, scalar in
            if isMark(scalar), let last = result.indices.last, result[last].kind != .other {
                result[last].text.unicodeScalars.append(scalar)
            } else {
                result.append((String(scalar), kind(of: scalar)))
            }
        }
        return clusters.indices.reduce(into: [String]()) { words, index in
            let cluster = clusters[index]
            guard cluster.kind != .other else {
                if words.last?.isEmpty == false { words.append("") }
                return
            }
            let prevKind = index > 0 ? clusters[index - 1].kind : .other
            let nextKind: Kind? = index + 1 < clusters.count ? clusters[index + 1].kind : nil
            let startsNewWord =
                switch (prevKind, cluster.kind, nextKind) {
                    case (.other, _, _), (.lower, .upper, _), (.number, .upper, _), (.upper, .upper, .lower), (.upper, .number, _), (.lower, .number, _), (.number, .lower, _): true
                    default: false
                }
            if startsNewWord || words.isEmpty {
                words.append(cluster.text.lowercased())
            } else {
                words[words.endIndex - 1] += cluster.text.lowercased()
            }
        }
        .filter { word in !word.isEmpty }
        .joined(separator: " ")
    }
}
