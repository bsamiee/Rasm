public import SwiftDiagnostics
internal import SwiftParser
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

// --- [OPERATIONS] ----------------------------------------------------------------------

public struct OptionSetMacro: MemberMacro, ExtensionMacro, Sendable {
    public static func expansion(
        of attribute: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax, conformingTo _: [TypeSyntax], in context: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [DeclSyntax] {
        let annotated = try requireAnnotatedStruct(macro: "@OptionSet", declaration: declaration, in: context)
        let rawType = try rawValueType(in: attribute)
        let access = annotated.access

        let rawValueOverrides = annotated.members.flatMap { node in
            node.projecting { member -> [PatternBindingSyntax] in
                switch member.as(VariableDeclSyntax.self) {
                case let variable? where !variable.modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) }):
                    variable.bindings.filter { $0.pattern.as(IdentifierPatternSyntax.self).map { unescape($0.identifier) } == "rawValue" }
                default: []
                }
            }
        }
        let initOverrides = annotated.members.flatMap { node in
            node.projecting { member -> [InitializerDeclSyntax] in
                switch member.as(InitializerDeclSyntax.self) {
                case let initializer? where initializer.optionalMark == nil && initializer.genericParameterClause == nil && initializer.signature.parameterClause.parameters.count == 1
                    && initializer.signature.parameterClause.parameters.first?.firstName.text == "rawValue":
                    [initializer]
                default: []
                }
            }
        }

        let storage = [
            synthesize("\(access) let rawValue: \(rawType.trimmed)", unless: rawValueOverrides),
            synthesize("\(access) init(rawValue: \(rawType.trimmed)) { self.rawValue = rawValue }", unless: initOverrides)
        ].compactMap(\.self)

        let optionsEnum = annotated.members.lazy.compactMap { $0.unconditional?.as(EnumDeclSyntax.self) }.first { unescape($0.name) == "Options" }
        let optionDecls: [DeclSyntax] =
            switch optionsEnum {
            case nil: []
            case let nested?: try optionMembers(from: nested, access: access, in: context)
            }
        return storage + optionDecls
    }

    public static func expansion(
        of _: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
        in _: some MacroExpansionContext
    ) throws(DiagnosticsError) -> [ExtensionDeclSyntax] {
        let qualified = protocols.compactMap(nominalName).map { TypeSyntax("Swift::\(raw: $0)") }
        return declaration.is(StructDeclSyntax.self) && !qualified.isEmpty ? [extensionDeclaration(of: type, conformingTo: qualified) {}] : []
    }

    // --- [ANALYSIS]

    private static func rawValueType(in attribute: AttributeSyntax) throws(DiagnosticsError) -> TypeSyntax {
        let genericArgument: GenericArgumentSyntax.Argument? =
            switch attribute.attributeName.as(TypeSyntaxEnum.self) {
            case .identifierType(let identifier): identifier.genericArgumentClause?.arguments.first?.argument
            case .memberType(let member): member.genericArgumentClause?.arguments.first?.argument
            default: nil
            }
        return switch genericArgument {
        case .type(let type): type
        default: throw DiagnosticsError(refusing: attribute, "@OptionSet requires a RawType generic argument, such as @OptionSet<UInt8>")
        }
    }

    private static func optionMembers(from nested: EnumDeclSyntax, access: DeclModifierListSyntax, in context: some MacroExpansionContext) throws(DiagnosticsError) -> [DeclSyntax] {
        let regions = try configuredRegions(in: nested.memberBlock.members, context: context)
        let members = conditionalMembers(in: nested.memberBlock.members, configured: regions)
        let cases = members.flatMap { $0.projecting { $0.as(EnumCaseDeclSyntax.self).map { Array($0.elements) } ?? [] } }
        let collisions = collisionDiagnostics(
            in: cases, keyedBy: { unescape($0.name) },
            diagnose: { entry, name in Diagnostic(node: entry.name, message: MacroExpansionErrorMessage("Duplicate option '\(name)' in @OptionSet Options")) })
        let payloadDiagnostics = cases.flatMap(\.values).compactMap { entry in
            entry.parameterClause.map { clause in Diagnostic(node: clause, message: MacroExpansionErrorMessage("@OptionSet Options cases cannot carry associated values")) }
        }
        try validate(collisions + payloadDiagnostics, in: context)

        return nested.inheritanceClause?.inheritedTypes.isEmpty == false
            ? buildMemberDecls(in: cases) { entry in "\(access) static let \(entry.name.trimmed) = Self(rawValue: 1 << Options.\(entry.name.trimmed).rawValue)" }
            : try sequentialOptionMembers(from: cases, access: access, on: nested)
    }

    private static func sequentialOptionMembers(
        from cases: [ConditionalMember<EnumCaseElementSyntax>], access: DeclModifierListSyntax, on nested: EnumDeclSyntax
    ) throws(DiagnosticsError) -> [DeclSyntax] {
        switch cases.first(where: { $0.unconditional == nil }) {
        case .some: throw DiagnosticsError(refusing: nested, "Add an integer raw type to Options (e.g. enum Options: Int) when using #if branches")
        case nil:
            cases.compactMap(\.unconditional).enumerated().map { index, entry in "\(access) static let \(entry.name.trimmed) = Self(rawValue: 1 << \(raw: index))" }
        }
    }
}
