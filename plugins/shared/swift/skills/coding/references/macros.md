# [MACROS]

`SwiftSyntaxMacros` macro roles, compile-time error-reason formatters, flat-tagged discriminated union codecs, static member validation replacing `Mirror`, `SwiftDiagnostics` + `FixIt`, and `repeat each` parameter packs. Use `../SKILL.md` for macro-vs-generics selection and `buildPartialBlock`.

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
    static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in context: some MacroExpansionContext,
    ) -> ExprSyntax {
        guard let argument = node.arguments.first?.expression else { return "()" }
        return "(\(argument), \(literal: argument.trimmedDescription))"
    }
}

@main
struct PluginRegistry: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [StringifyExpressionMacro.self]
}
```

- Narrow `names:` specifiers (`named(...)`, `prefixed(...)`, `suffixed(...)`, `arbitrary`) to preserve incremental build speed
- `ExtensionMacro` receives unconfirmed protocols in `conformingTo:`; return `[]` when empty to prevent duplicate conformance errors
- Macros inspect syntactic AST alone without semantic type resolution; never assume resolution of typealiases or imported extensions
- Override `Macro.formatMode` to `.disabled` for verbatim whitespace-sensitive code; `.auto` formats via `SwiftBasicFormat`

## [02]-[COMPILE_TIME_ERROR_REASON_FORMATTERS]

Replacing `Mirror(reflecting:)` with an `@attached(extension)` / `@attached(member)` macro generates compile-time exhaustive `switch` branches for domain error reasons under `.strictMemorySafety()` with zero runtime reflection overhead:

```swift
struct ErrorReasonFormatterMacro: MemberMacro {
    static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext,
    ) throws -> [DeclSyntax] {
        guard let enumDecl = declaration.as(EnumDeclSyntax.self) else { return [] }
        let arms = enumDecl.memberBlock.members
            .compactMap { $0.decl.as(EnumCaseDeclSyntax.self) }.flatMap(\.elements)
            .map { element in
                let bind = (element.parameterClause?.parameters.isEmpty ?? true) ? "" : "(let value)"
                return "case .\(element.name.text)\(bind): (\"\(element.name.text)\", \"\(element.name.text)\")"
            }.joined(separator: "\n")
        return ["var wireCase: (label: String, words: String) { switch self { \(raw: arms) } }"]
    }
}
```

- Propagate declaration ACL (`public`, `package`, `internal`) from `declaration.modifiers` onto synthesized `wireCase` properties
- Inspect `OptionalTypeSyntax` / `Optional<...>` to omit `nil` values cleanly inside synthesized value arrays without existential boxing
- Detect `indirect case` and nested tuples directly from `EnumCaseParameterSyntax` during expansion
- Handle empty enums explicitly via `context.diagnose(...)` instead of emitting uncompilable empty `switch` bodies

## [03]-[FLAT_TAGGED_ENUM_CODING_MACROS]

Flat discriminated JSON unions (`{"_tag": "caseName", ...fields}`) encode and decode in one container pass via `@attached(extension)` macros, handling unlabeled single-struct payloads (forwarded directly into the flat container), mixed labeled parameters, Swift keyword escaping (`default`, `return`), and `Optional` fields (`encodeIfPresent` / `decodeIfPresent`):

```swift
struct FlatTaggedEncodableMacro: ExtensionMacro {
    static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext,
    ) throws -> [ExtensionDeclSyntax] {
        guard let enumDecl = declaration.as(EnumDeclSyntax.self) else { return [] }
        let arms = enumDecl.memberBlock.members
            .compactMap { $0.decl.as(EnumCaseDeclSyntax.self) }.flatMap(\.elements)
            .map { "case .\($0.name.text): try container.encode(\"\($0.name.text)\", forKey: _TagKey(stringValue: \"_tag\"))" }
            .joined(separator: "\n")
        let ext: DeclSyntax = "extension \(type.trimmed): Encodable { func encode(to encoder: any Encoder) throws { \(raw: arms) } }"
        return [ext.cast(ExtensionDeclSyntax.self)]
    }
}
```

- Single-field unlabeled payloads (`case moved(RectPayload)`) call `payload.encode(to: encoder)` directly so fields flatten beside `_tag`
- `Optional` associated parameters emit `encodeIfPresent` and `decodeIfPresent` so absent keys decode to `nil` without failing
- Nested types carrying `@TaggedDecodable` enforce `>= fileprivate` access on synthesized nested `CodingKeys` per SE-0169
- Escape Swift keywords on synthesized `CodingKeys` enum cases (`case `default` = "default"`) while emitting unescaped wire literals (`"default"`)

## [04]-[STATIC_MEMBER_VALIDATION_MACROS]

Where runtime `Mirror` previously iterated struct fields or enum cases for validation, `MemberMacro` inspects `StructDeclSyntax` / `EnumDeclSyntax` at compile time, generating static field tables and typed validation with zero reflection or `.strictMemorySafety()` warnings:

```swift
struct StaticSchemaKeysMacro: MemberMacro {
    static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext,
    ) throws -> [DeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else { return [] }
        let storedNames = structDecl.memberBlock.members
            .compactMap { $0.decl.as(VariableDeclSyntax.self) }
            .flatMap(\.bindings).filter { $0.accessorBlock == nil }
            .compactMap { $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text }
        let literalList = storedNames.map { "\"\($0)\"" }.joined(separator: ", ")
        return ["static let schemaFieldNames: [String] = [\(raw: literalList)]"]
    }
}
```

- Filtering `binding.accessorBlock == nil` separates stored properties from computed properties in AST scans
- Static field arrays avoid `Mirror` allocations completely and expose compile-time field inventories to serializers or UI tables
- Combine `StaticSchemaKeysMacro` with `SwiftDiagnostics` to reject unsupported mutable `var` fields or non-`Sendable` declarations at build time

## [05]-[DIAGNOSTICS_FIXITS_AND_LEXICAL_HYGIENE]

Emit actionable compiler errors via `SwiftDiagnostics` attached to offending child syntax nodes instead of throwing opaque strings or producing broken syntax expansions:

```swift
enum MacroIssue: String, DiagnosticMessage {
    case expectedEnum, emptyEnum

    var diagnosticID: MessageID { MessageID(domain: "CodingMacros", id: rawValue) }
    var severity: DiagnosticSeverity { .error }
    var message: String {
        switch self { case .expectedEnum: "Enum only"; case .emptyEnum: "Declare at least one case" }
    }
}

func validateEnum(_ decl: some DeclGroupSyntax, at node: AttributeSyntax, in ctx: some MacroExpansionContext) -> EnumDeclSyntax? {
    guard let enumDecl = decl.as(EnumDeclSyntax.self) else {
        ctx.diagnose(Diagnostic(node: node, message: MacroIssue.expectedEnum)); return nil
    }
    return enumDecl
}
```

- Return `[]` right after `context.diagnose(...)` on fatal input errors so Swift suppresses cascading errors in partial expansions
- Attach `FixIt(message:changes:)` using `FixIt.Change.replace(oldNode:newNode:)` for mechanical corrections such as missing access modifiers
- Generate collision-free temporary bindings via `context.makeUniqueName("value")` when expanding inside user functions or bodies
- Inspect `context.lexicalContext` to propagate enclosing `@MainActor` isolation or generic constraints into generated extensions

## [06]-[PARAMETER_PACKS]

Prefer `repeat each` parameter packs and result builders (`../SKILL.md`) over macros whenever heterogeneous arity alone drives boilerplate:

```swift
struct PackFailure<Failure: Error & Sendable>: Error, Sendable { let errors: [Failure] }

func combineChecks<each Value: Sendable, Failure: Error & Sendable>(
    _ checks: repeat Result<each Value, Failure>,
) -> Result<(repeat each Value), PackFailure<Failure>> {
    var failures: [Failure] = []
    for case .failure(let error) in repeat each checks { failures.append(error) }
    return failures.isEmpty
        ? Result { () throws(Failure) in (repeat try (each checks).get()) }.mapError { PackFailure(errors: [$0]) }
        : .failure(PackFailure(errors: failures))
}
```

- `for value in repeat each pack` iterates parameter packs without closure allocation while preserving `break`, `return`, and typed `throws(E)`
- Paired pack constraints (`where repeat each Input: Codable`) enforce equal arity and per-position conformances at compile time
- `swift-syntax` macro targets import `SwiftSyntax`, `SwiftSyntaxBuilder`, `SwiftSyntaxMacros`, `SwiftDiagnostics`, `SwiftCompilerPlugin`
