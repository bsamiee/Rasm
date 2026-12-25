public import SwiftDiagnostics
public import SwiftSyntax
public import SwiftSyntaxMacros

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct DefaultedCodableMacro: ExtensionMacro, Sendable {
    private struct Field {
        let name: TokenSyntax
        let type: TypeSyntax?
        let isDefaulted: Bool
    }

    public static func expansion(
        of attribute: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let (target, access, members) = try declaration.members(as: StructDeclSyntax.self, kind: "a struct", annotatedBy: attribute, in: context)
        let stored = members.all(VariableDeclSyntax.self).filter { !$0.modifiers.contains { [.keyword(.static), .keyword(.lazy)].contains($0.name.tokenKind) } }.flatMap(storedFields)
        let grouped = stored.filter { !$0.pattern.is(IdentifierPatternSyntax.self) }
        let keys = members.all(EnumDeclSyntax.self).first { unescape($0.name) == "CodingKeys" }
        let declared = keys.map { keys in Set(keys.memberBlock.members.map(\.decl).all(EnumCaseDeclSyntax.self).flatMap(\.elements).map { unescape($0.name) }) }
        let fields = stored.compactMap { binding in
            binding.pattern.as(IdentifierPatternSyntax.self).map { Field(name: $0.identifier.trimmed, type: binding.typeAnnotation?.type, isDefaulted: binding.initializer != nil) }
        }.filter { field in declared?.contains(unescape(field.name)) ?? true }
        let key = { (field: Field) in declared == nil ? literal(unescape(field.name)) : ".\(field.name)" }
        let container = "container(keyedBy: \(declared == nil ? "Encoding::StringCodingKey" : "CodingKeys").self)"
        let reads = fields.filter { !$0.isDefaulted }.map { field in "self.\(field.name) = try fields.decode(forKey: \(key(field)))" }
        let overrides = fields.filter(\.isDefaulted).map { field in "self.\(field.name) = try fields.decode(forKey: \(key(field)), default: self.\(field.name))" }
        let generics = target.genericParameterClause?.parameters.map { unescape($0.name) } ?? []
        return switch grouped {
        case let grouped where !grouped.isEmpty: throw DiagnosticsError(diagnostics: grouped.map { Diagnostic(at: $0, "Each field needs a name of its own") })
        default:
            extensionDeclaration(
                of: type, conformingTo: protocols.map { "Swift::\($0.trimmedDescription)" }, bounds: genericBounds(on: generics, namedIn: fields.compactMap(\.type), to: "Swift::Codable"),
                [
                    """
                    \(access)init(from decoder: any Swift::Decoder) throws(any Swift::Error) {
                    let fields = try decoder.\(container)
                    \((reads + overrides).joined(separator: "\n"))
                    }
                    """,
                    """
                    \(access)func encode(to encoder: any Swift::Encoder) throws(any Swift::Error) {
                    var fields = encoder.\(container)
                    \(fields.map { field in "try fields.encode(self.\(field.name), forKey: \(key(field)))" }.joined(separator: "\n"))
                    }
                    """
                ])
        }
    }

    private static func storedFields(of variable: VariableDeclSyntax) -> [PatternBindingSyntax] {
        variable.bindings.filter { binding in !(binding.initializer != nil && variable.bindingSpecifier.tokenKind == .keyword(.let)) && isStored(binding) }
    }

    private static func isStored(_ binding: PatternBindingSyntax) -> Bool {
        switch binding.accessorBlock?.accessors {
        case nil: true
        case .accessors(let accessors): accessors.allSatisfy { [.keyword(.willSet), .keyword(.didSet)].contains($0.accessorSpecifier.tokenKind) }
        default: false
        }
    }
}
