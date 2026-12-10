package import SwiftSyntax
import SwiftSyntaxBuilder

// --- [OPERATIONS] ----------------------------------------------------------------------

private final class GenericUsageVisitor: SyntaxVisitor {
    let declared: Set<String>
    private(set) var used: Set<String> = []

    init(declared: Set<String>) {
        self.declared = declared
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
        if declared.contains(node.name.text) { _ = used.insert(node.name.text) }
        return .visitChildren
    }
}

package func usedGenericParameters(in types: [TypeSyntax], declared: [String]) -> [String] {
    guard !declared.isEmpty, !types.isEmpty else { return [] }
    let visitor = GenericUsageVisitor(declared: Set(declared))
    types.forEach { type in visitor.walk(type) }
    return declared.filter { name in visitor.used.contains(name) }
}

package func whereClause(for genericNames: [String], conformances: [String]) -> String {
    guard !genericNames.isEmpty, !conformances.isEmpty else { return "" }
    let constraints = genericNames.flatMap { name in conformances.map { proto in "\(name): \(proto)" } }
    return " where \(constraints.joined(separator: ", "))"
}

package func switchExpression(subject: ExprSyntax, cases: SwitchCaseListSyntax) -> CodeBlockItemSyntax {
    if cases.isEmpty {
        "switch \(subject) {}"
    } else {
        CodeBlockItemSyntax(
            item: .expr(
                ExprSyntax(
                    SwitchExprSyntax(
                        switchKeyword: .keyword(.switch, trailingTrivia: .space),
                        subject: subject,
                        leftBrace: .leftBraceToken(leadingTrivia: .space, trailingTrivia: .newline),
                        cases: cases,
                        rightBrace: .rightBraceToken(leadingTrivia: .newline),
                    )
                )
            )
        )
    }
}

package func extensionDeclaration(
    of type: some TypeSyntaxProtocol,
    conformingTo protocols: [TypeSyntax],
    whereClause: String,
    body: String,
) throws -> ExtensionDeclSyntax {
    let conformance = protocols.isEmpty ? "" : ": \(protocols.map(\.trimmedDescription).joined(separator: ", "))"
    let constraint = protocols.isEmpty ? "" : whereClause
    return try ExtensionDeclSyntax(
        """
        nonisolated extension \(raw: type.trimmedDescription)\(raw: conformance)\(raw: constraint) {
        \(raw: body)
        }
        """
    )
}
