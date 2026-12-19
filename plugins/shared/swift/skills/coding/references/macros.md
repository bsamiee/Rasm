# [MACROS]

`SwiftSyntaxMacros` roles and their limits, diagnostics on syntax nodes, and macros writing case switches, tagged enum encoding, and stored field tables.

## [01]-[MACRO_ROLES_AND_CONSTRAINTS]

`SwiftSyntaxMacros` provides freestanding and attached macro protocols refining `Macro: SendableMetatype`. Compiler plugins register implementations inside one `CompilerPlugin` `.macro` target in `Package.swift`:

| [INDEX] | [ATTRIBUTE]                  | [PROTOCOL]             | [SYNTHESIZES]                                                 |
| :-----: | :--------------------------- | :--------------------- | :------------------------------------------------------------ |
|  [01]   | `@freestanding(expression)`  | `ExpressionMacro`      | Single `ExprSyntax` replacing `#macro(...)`                   |
|  [02]   | `@freestanding(declaration)` | `DeclarationMacro`     | Zero or more peer `DeclSyntax` declarations                   |
|  [03]   | `@freestanding(codeItem)`    | `CodeItemMacro`        | Statements and declarations inside bodies                     |
|  [04]   | `@attached(peer)`            | `PeerMacro`            | Sibling declarations beside annotated declaration             |
|  [05]   | `@attached(accessor)`        | `AccessorMacro`        | `get`, `set`, `willSet`, `didSet`, `init`, `borrow`, `mutate` |
|  [06]   | `@attached(memberAttribute)` | `MemberAttributeMacro` | Attributes attached to members of a type or extension         |
|  [07]   | `@attached(member)`          | `MemberMacro`          | Stored properties, methods, initializers, or nested types     |
|  [08]   | `@attached(extension)`       | `ExtensionMacro`       | `ExtensionDeclSyntax` adding conformances and methods         |
|  [09]   | `@attached(body)`            | `BodyMacro`            | Complete function or closure body replacement                 |
|  [10]   | `@attached(preamble)`        | `PreambleMacro`        | Leading statements inserted before existing function body     |

```swift
struct StringifyExpressionMacro: ExpressionMacro {
    static func expansion(of node: some FreestandingMacroExpansionSyntax, in context: some MacroExpansionContext) -> ExprSyntax {
        node.arguments.first.map { argument -> ExprSyntax in "(\(argument.expression), \(literal: argument.expression.trimmedDescription))" } ?? "()"
    }
}

@main struct PluginRegistry: CompilerPlugin { let providingMacros: [any Macro.Type] = [StringifyExpressionMacro.self] }
```

- `swift-syntax` macro targets import `SwiftSyntax`, `SwiftSyntaxBuilder`, `SwiftSyntaxMacros`, `SwiftDiagnostics`, and `SwiftCompilerPlugin`
- `codeItem` and `preamble` roles need experimental features that release compilers refuse to enable
- Declarations list each name they write in `names:` (`named(caseLabel)`), as an unlisted name fails to compile and `arbitrary` fails at file scope
- `ExtensionMacro` receives only protocols its type does not already state, so an empty `conformingTo:` returns `[]` in place of a second conformance
- Macros read syntax with no types, so `T?` is `OptionalTypeSyntax`, while `Optional<T>` and an alias of either are plain identifier types
- Override `Macro.formatMode` to `.disabled` for verbatim whitespace-sensitive code; `.auto` formats via `SwiftBasicFormat`

## [02]-[DIAGNOSTICS]

`MacroExpansionContext.diagnose(_:)` places an error on one syntax node, where a thrown error covers its whole attribute and an empty expansion says nothing until a use of its missing member fails:

```swift
enum MacroIssue: String, DiagnosticMessage {
    case expectedEnum = "Attach to an enum"
    case expectedStruct = "Attach to a struct"

    var message: String { rawValue }
    var diagnosticID: MessageID { MessageID(domain: "CaseMacros", id: "\(self)") }
    var severity: DiagnosticSeverity { .error }
}

extension MacroExpansionContext {
    func require<Target: DeclSyntaxProtocol>(
        _: Target.Type, _ declaration: some DeclGroupSyntax, at node: AttributeSyntax, or issue: MacroIssue
    ) -> Target? {
        declaration.as(Target.self) ?? rejected(node, issue)
    }

    func rejected<Target>(_ node: AttributeSyntax, _ issue: MacroIssue) -> Target? {
        diagnose(Diagnostic(node: node, message: issue))
        return nil
    }
}
```

- Fatal input errors expand to `[]` beside their `context.diagnose(...)`, so Swift suppresses cascading errors from a partial expansion
- Attach `FixIt(message:changes:)` using `FixIt.Change.replace(oldNode:newNode:)` for mechanical corrections (a missing access modifier)
- Use `context.makeUniqueName` for generated locals. Interpolate syntax nodes as syntax and encoded names as `literal:` strings
- `context.lexicalContext` holds each enclosing declaration without its members, so an expansion reads an outer `@MainActor` or generic clause there

## [03]-[CASE_SWITCHES]

`@attached(member)` writes one exhaustive `switch` over an enum's cases, so error text follows each rename and no `Mirror` reads a value at run time:

```swift
extension DeclGroupSyntax {
    var access: DeclModifierListSyntax { modifiers.filter { [.keyword(.public), .keyword(.package)].contains($0.name.tokenKind) } }
}

extension EnumDeclSyntax {
    var elements: [EnumCaseElementSyntax] { memberBlock.members.compactMap { $0.decl.as(EnumCaseDeclSyntax.self) }.flatMap(\.elements) }
}

struct CaseLabelMacro: MemberMacro {
    static func expansion(
        of node: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        context.require(EnumDeclSyntax.self, declaration, at: node, or: .expectedEnum).map { target -> [DeclSyntax] in
            let arms = target.elements.map { element in
                let label = element.name.identifier?.name ?? element.name.text
                return "case .\(element.name.text): \(ExprSyntax(literal: label))"
            }
            return ["\(target.access)var caseLabel: String { switch self { \(raw: arms.joined(separator: "\n")) } }"]
        } ?? []
    }
}
```

- `name.text` keeps the backticks of an escaped name, which a pattern needs, and `name.identifier?.name` drops them for text and wire keys
- Give generated members the access promised by the macro API. A public enclosing type alone leaves members internal
- Preserve conditional compilation around generated switch cases. A direct member scan omits declarations inside `IfConfigDeclSyntax`

## [04]-[TAGGED_ENUM_ENCODING]

`@attached(extension)` writes an enum as one flat object (`{"_tag": "named", "title": "Plan"}`), each labeled value under its label, and an unlabeled value encoding its own fields beside `_tag`. `TagKey` is a `CodingKey` over any string, with an unlabeled `init`, that a runtime library beside its macro declares:

```swift
struct TaggedEncodableMacro: ExtensionMacro {
    static func expansion(
        of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        try context.require(EnumDeclSyntax.self, declaration, at: node, or: .expectedEnum).map { target in
            try protocols.map { conformance in
                try ExtensionDeclSyntax("""
                    extension \(type.trimmed): \(conformance.trimmed) {
                        \(target.access)func encode(to encoder: any Encoder) throws {
                            var container = encoder.container(keyedBy: TagKey.self)
                            switch self { \(raw: target.elements.map(arm).joined(separator: "\n")) }
                        }
                    }
                    """)
            }
        } ?? []
    }

    private static func arm(_ element: EnumCaseElementSyntax) -> String {
        let fields = (element.parameterClause?.parameters).map(Array.init) ?? []
        let bindings = fields.indices.map { "let field\($0)" }.joined(separator: ", ")
        let writes = zip(fields.indices, fields).map { index, field in
            switch field.firstName?.identifier {
            case .some(let key):
                "try container.encode\(field.type.is(OptionalTypeSyntax.self) ? "IfPresent" : "")(field\(index), forKey: TagKey(\"\(key.name)\"))"
            case .none: "try field\(index).encode(to: encoder)"
            }
        }
        let tag = "try container.encode(\"\(element.name.identifier?.name ?? element.name.text)\", forKey: TagKey(\"_tag\"))"
        return (["case .\(element.name.text)\(fields.isEmpty ? "" : "(\(bindings))"):", tag] + writes).joined(separator: "\n")
    }
}
```

- Flatten a payload through a keyed encoding contract. Place scalar and unkeyed payloads under a payload key
- Reserve the tag key in both the enclosing case and flattened payload. Encode and decode through the same key plan
- Use a typed runtime field operation to select optional handling. Syntax alone cannot resolve aliases of `Optional`

## [05]-[STORED_FIELD_TABLES]

`MemberMacro` reads stored properties at compile time and writes their names as a static table, which validation and serializers read in place of `Mirror`:

```swift
struct StoredFieldsMacro: MemberMacro {
    static func expansion(
        of node: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax, conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        context.require(StructDeclSyntax.self, declaration, at: node, or: .expectedStruct).map { target -> [DeclSyntax] in
            let names = target.memberBlock.members.compactMap { $0.decl.as(VariableDeclSyntax.self) }.filter {
                !$0.modifiers.contains { $0.name.tokenKind == .keyword(.static) }
            }.flatMap(\.bindings).filter(isStored).compactMap { $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.identifier?.name }
            return ["\(target.access)static let storedFields: [String] = \(literal: names)"]
        } ?? []
    }

    private static func isStored(_ binding: PatternBindingSyntax) -> Bool {
        switch binding.accessorBlock?.accessors {
        case .none: true
        case .getter: false
        case .accessors(let list): list.allSatisfy { [.keyword(.willSet), .keyword(.didSet)].contains($0.accessorSpecifier.tokenKind) }
        }
    }
}
```

- `accessorBlock == nil` alone takes in `static` members and drops properties with `willSet` or `didSet`, which store their value
- Attached macros see members their type's body states and never those of an extension or another macro
- `context.diagnose(...)` on an unsupported field fails its build, where an omitted field leaves the table incomplete silently
