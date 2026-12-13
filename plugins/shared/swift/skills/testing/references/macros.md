# [MACROS]

Macro tests compare expansion text and diagnostics, while the compiled meaning of an expansion is proved by a test that uses the macro. Snippets test `URLMacro`, a freestanding `#url("...")` refusing anything other than a string literal.

## [01]-[EXPANSIONS]

`assertMacroExpansion` runs an implementation as a function over source text, so a breakpoint inside it binds and no plug-in process starts:

```swift
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import SwiftSyntaxMacrosTestSupport
import Testing

@testable import WebMacros

@Suite struct URLMacroTests {
    let macros = ["url": MacroSpec(type: URLMacro.self)]

    @Test func expandsALiteral() {
        let call = #"let home = #url("https://a.test")"#
        assertMacroExpansion(call, expandedSource: #"let home = URL(string: "https://a.test")!"#, macroSpecs: macros)
    }

    @Test func refusesAVariable() {
        let refusal = DiagnosticSpec(message: "needs a string literal", line: 1, column: 1)
        assertMacroExpansion("#url(address)", expandedSource: "#url(address)", diagnostics: [refusal], macroSpecs: macros)
    }
}
```

- `SwiftSyntaxMacrosTestSupport` records Swift Testing issues, and a mismatch prints a line diff followed by the whole expansion
- `MemberImportVisibility` takes `SwiftSyntaxMacroExpansion` for `MacroSpec` and `SwiftSyntaxMacrosGenericTestSupport` for `DiagnosticSpec`
- `MacroSpec(type:conformances:)` repeats the list of `@attached(extension, conformances:)`, and `expansion` receives none without it
- Module-qualified uses (`@Module::Macro`) expand only where `MacroSpec(type:moduleName:)` names that module, from swift-syntax 605
- Names from `makeUniqueName("value")` expand to `__macro_local_5valuefMu_`, and to `__macro_local_5valuefMu0_` on their second use
- Declarations written around a call reach `context.lexicalContext`, innermost first, so a macro reading its enclosing type is tested inside one
- Macro modules build for the host alone, so a suite for another platform places these tests under `#if canImport(WebMacros)`

## [02]-[DIAGNOSTICS]

Each refusal is a test of message, line, and column, as a diagnostic at the wrong node points its reader at correct code:
- `expandedSource` of a refused freestanding macro is its call, left as written
- Columns count from 1 over UTF-8, and an error thrown from `expansion` stands at the macro's own start
- Failures print an unexpected diagnostic at its place within the macro's own text (`1:1`), where `DiagnosticSpec` takes its place in the whole source
- `DiagnosticSpec(fixIts:)` checks fix-it messages, and `fixedSource:` of the assertion checks the text applying them yields
- Warnings take `severity: .warning`, as the default accepts errors alone

## [03]-[COMPILED_USE]

Expansion tests pass for text that does not compile, so a second target uses each macro and tests what the result does:
- Types with a generic parameter, an access modifier, a nested name, and a member named as a local of the expansion each take one use
- Uses stand under the settings clients build with, as an expansion missing `any` or an import fails only there
- Programs a macro must refuse stay in expansion tests, as a test target holding one does not compile

Uses that compile and answer wrong show what the compiler received, which can differ from expansion text of a test:

```sh
swift build --target <Target> -v -Xswiftc -Xfrontend -Xswiftc -dump-macro-expansions
```

- Expansions print under `@__swiftmacro_<name>` headers for files that build compiles, so an unchanged file is touched first
- Output without `-v` leaves them out
