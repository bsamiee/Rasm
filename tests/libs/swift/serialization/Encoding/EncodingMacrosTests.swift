internal import CustomDump
internal import EncodingMacros
internal import Foundation
internal import SwiftDiagnostics
internal import SwiftIfConfig
internal import SwiftParser
internal import SwiftSyntax
internal import SwiftSyntaxMacroExpansion
internal import SwiftSyntaxMacros
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let macros: [String: any Macro.Type] = [
    "DefaultedCodable": DefaultedCodableMacro.self, "DomainError": DomainErrorMacro.self, "TaggedCodable": TaggedCodableMacro.self, "TaggedEncodable": TaggedCodableMacro.self,
    "TaggedDecodable": TaggedCodableMacro.self
]

private let refusals: [(String, [String])] = [
    ("@TaggedCodable struct Window {}", ["@TaggedCodable can only be attached to an enum"]), ("@DomainError struct Window {}", ["@DomainError can only be attached to an enum"]),
    ("struct Outer { @DomainError private enum Failure { case ended } }", ["@DomainError on a nested type needs at least fileprivate access"]),
    ("@TaggedCodable(cases: .capitalized) enum Event { case open, Open }", ["Tag 'Open' names more than one case"]),
    ("@TaggedCodable enum Event { case open(id: Int), open(name: String) }", ["Tag 'open' names more than one case"]),
    ("@TaggedCodable enum Event { case open(_tag: Int) }", ["Case 'open' writes key '_tag' twice"]),
    (#"@TaggedCodable(tag: "kind") enum Event { case open(kind: Int) }"#, ["Case 'open' writes key 'kind' twice"]),
    ("@TaggedCodable(tag: key) enum Event { case open }", ["The tag key must be a string literal"]),
    ("@TaggedCodable(cases: casing) enum Event { case open }", ["The casing must be .declared or .capitalized"]),
    ("@TaggedCodable enum Event { case open(_tag: Int), Open }", ["Case 'open' writes key '_tag' twice"]), ("@TaggedCodable enum Event { case open, Open }", []),
    ("extension Outer { @DomainError fileprivate enum Failure { case ended } }", []), ("@DefaultedCodable enum Event { case open }", ["@DefaultedCodable can only be attached to a struct"]),
    ("@DefaultedCodable struct Policy { var (low, high) = (0, 1) }", ["Each field needs a name of its own"])
]

private func expanded(_ text: String) -> (source: String, diagnostics: [String]) {
    let source = Parser.parse(source: text)
    let linux = StaticBuildConfiguration(targetOSs: ["Linux"], languageVersion: VersionTuple(6), compilerVersion: VersionTuple(6, 5))
    let context = BasicMacroExpansionContext(sourceFiles: [source: .init(moduleName: "Suite", fullFilePath: "Suite.swift")], buildConfiguration: linux)
    let result = source.expand(macros: macros) { node in BasicMacroExpansionContext(sharingWith: context, lexicalContext: node.allMacroLexicalContexts()) }
    return (result.description, context.diagnostics.map(\.message))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct EncodingMacrosTests {
    @Test(arguments: refusals) func refusesADeclarationItCannotCode(source: String, messages: [String]) { expectNoDifference(expanded(source).diagnostics, messages) }

    @Test func codesTheCasesOfTheBuiltPlatformAlone() {
        let (source, diagnostics) = expanded("@TaggedEncodable enum Event {\n#if os(Linux)\ncase open\n#else\ncase open\ncase shut\n#endif\n}")
        expectNoDifference(diagnostics, [])
        expectNoDifference(source.components(separatedBy: "extension").last?.contains("shut"), false)
        expectNoDifference(source.components(separatedBy: "extension").last?.contains("case .open"), true)
    }
}
