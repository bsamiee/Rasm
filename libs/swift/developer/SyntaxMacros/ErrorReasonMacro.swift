internal import SwiftDiagnostics
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [MODELS] --------------------------------------------------------------------------

private struct ReasonCase {
    let pattern: String
    let label: String
    let words: String
    let parameterTypes: [TypeSyntax]
    let unlabeledPayload: TypeSyntax?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct ErrorReasonMacro: ExtensionMacro, Sendable {
    public static func expansion(
        of _: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        let analysis = try requireAnnotatedEnum(macro: "@ErrorReason", declaration: declaration, in: context)
        let collected = collectEnumMembers(in: analysis.enumDecl.memberBlock.members, macro: "@ErrorReason", parseCase: parseCase)
        guard collected.diagnostics.isEmpty else { throw DiagnosticsError(diagnostics: collected.diagnostics) }

        let cases = collected.nodes.allCases()
        let usedGenerics = usedGenericParameters(in: cases.flatMap(\.parameterTypes), declared: analysis.genericNames)
        let requested = Dictionary(grouping: protocols) { proto in ["ClassifyingReason", "Sendable"].first { name in name == nominalName(of: proto) } ?? "ErrorReason" }

        let wireBody = switchExpression(
            subject: "self",
            cases: buildSwitchCases(in: collected.nodes) { entry in
                switchCase(for: entry, in: context) { leaves in
                    let facts = leaves.map { leaf in "Errors::formatErrorFact(\(leaf))" }.joined(separator: ", ")
                    return "(\(ExprSyntax(literal: entry.label)), \(ExprSyntax(literal: entry.words)), \(leaves.isEmpty ? "[]" : "[\(facts)].compactMap(\\.self)"))"
                }
            })
        let underlyingBody = switchExpression(
            subject: "self",
            cases: buildSwitchCases(in: collected.nodes) { entry in
                switchCase(for: entry, in: context) { leaves in
                    let errors = leaves.map { leaf in "Errors::extractUnderlyingErrors(\(leaf))" }
                    return errors.count == 1 ? errors[0] : errors.isEmpty ? "[]" : "[\(errors.joined(separator: ", "))].flatMap(\\.self)"
                }
            })
        let reason = try extensionDeclaration(
            of: type, conformingTo: requested["ErrorReason", default: []], whereClause: whereClause(for: usedGenerics, conformances: ["Swift::Equatable"]),
            body: """
                    \(analysis.acl)var wireCase: (label: Swift::String, words: Swift::String, values: [Swift::String]) {
                        \(wireBody)
                    }
                    \(analysis.acl)var underlyingErrors: [any Swift::Error] {
                        \(underlyingBody)
                    }
                """)
        let sendable = try requested["Sendable"].map { conformances in
            try extensionDeclaration(of: type, conformingTo: conformances, whereClause: whereClause(for: usedGenerics, conformances: ["Swift::Sendable"]), body: "")
        }
        let classifying = try requested["ClassifyingReason"].flatMap { conformances in
            try classifierSwitch(over: collected.nodes, in: context).map { body in
                try extensionDeclaration(
                    of: type, conformingTo: conformances, whereClause: whereClause(for: usedGenerics, conformances: ["Swift::Equatable", "Swift::Sendable"]),
                    body: """
                            \(analysis.acl)init(classifying error: any Swift::Error) {
                                self = \(body)
                            }
                        """)
            }
        }
        return [reason, sendable, classifying].compactMap(\.self)
    }

    private static func parseCase(_ element: EnumCaseElementSyntax) -> (case: ReasonCase?, diagnostics: [Diagnostic]) {
        let label = unescape(element.name)
        return (
            ReasonCase(
                pattern: element.name.trimmedDescription, label: label, words: camelToWords(label), parameterTypes: (element.parameterClause?.parameters ?? []).map(\.type),
                unlabeledPayload: element.unlabeledPayload), []
        )
    }

    private static func switchCase(for entry: ReasonCase, in context: some MacroExpansionContext, result: ([String]) -> String) -> SwitchCaseSyntax {
        let bindings = entry.parameterTypes.map { type in bind(type, in: context) }
        let destructuring = bindings.flatMap(\.destructuring)
        let pattern = bindings.isEmpty ? entry.pattern : "\(entry.pattern)(\(bindings.map { binding in "let \(binding.name)" }.joined(separator: ", ")))"
        let value = result(bindings.flatMap(\.leaves))
        return destructuring.isEmpty
            ? "case .\(raw: pattern): \(raw: value)"
            : """
            case .\(raw: pattern):
                \(raw: destructuring.joined(separator: "\n    "))
                return \(raw: value)
            """
    }

    private static func bind(_ type: TypeSyntax, in context: some MacroExpansionContext) -> (name: String, destructuring: [String], leaves: [String]) {
        let name = context.makeUniqueName("value").trimmedDescription
        guard let elements = type.as(TupleTypeSyntax.self)?.elements, elements.count >= 2 else { return (name, [], [name]) }
        let parts = elements.map { element in bind(element.type, in: context) }
        return (name, ["let (\(parts.map(\.name).joined(separator: ", "))) = \(name)"] + parts.flatMap(\.destructuring), parts.flatMap(\.leaves))
    }

    private static func classifierSwitch(over nodes: [EnumMemberNode<ReasonCase>], in context: some MacroExpansionContext) -> CodeBlockItemSyntax? {
        let payloads = nodes.allCases().compactMap(\.unlabeledPayload).filter { type in nominalName(of: type).map { name in !["NSError", "Optional"].contains(name) } ?? false }
        let claimed = Dictionary(grouping: payloads, by: \.trimmedDescription).filter { _, claims in claims.count == 1 }
        let arms = buildSwitchCases(in: nodes) { entry -> SwitchCaseSyntax? in
            switch entry.unlabeledPayload?.trimmedDescription {
            case let type? where claimed[type] != nil:
                let value = context.makeUniqueName("value")
                return "case let \(value) as \(raw: type): .\(raw: entry.pattern)(\(value))"
            case nil where entry.label == "cancelled" && entry.parameterTypes.isEmpty: return "case is _Concurrency::CancellationError: .\(raw: entry.pattern)"
            default: return nil
            }
        }
        return nodes.allCases().first { entry in ["filesystem", "foundation"].contains(entry.label) && entry.unlabeledPayload.flatMap(nominalName) == "NSError" }.map { fallback in
            let rest: SwitchCaseSyntax = "default: .\(raw: fallback.pattern)(error as NSError)"
            return switchExpression(subject: "error as Any", cases: SwitchCaseListSyntax(Array(arms) + [.switchCase(rest.with(\.trailingTrivia, .newline))]))
        }
    }

    private static func camelToWords(_ label: String) -> String {
        let words = /(?:[\p{Lu}\p{Lt}]\p{M}*+)+(?![\p{Ll}\p{Lm}\p{Lo}])|(?:[\p{Lu}\p{Lt}]\p{M}*+)?(?:[\p{Ll}\p{Lm}\p{Lo}]\p{M}*+)+|(?:\p{N}\p{M}*+)+/
        return label.matches(of: words.matchingSemantics(.unicodeScalar)).map { word in word.output.lowercased() }.joined(separator: " ")
    }
}
