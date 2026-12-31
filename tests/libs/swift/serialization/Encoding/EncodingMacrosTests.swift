internal import SwiftDiagnostics
internal import SwiftIfConfig
internal import SwiftSyntax
internal import SwiftSyntaxMacroExpansion
internal import SwiftSyntaxMacrosGenericTestSupport
internal import SwiftSyntaxMacrosTestSupport
internal import Testing

@testable internal import EncodingMacros

// --- [FIXTURES] ------------------------------------------------------------------------

private let conditionalTag = """
    enum Event: Encodable {
        case open
        #if os(Linux)
        case Open
        #endif
    }
    """

private struct Finding: Sendable {
    let id: String
    let message: String
    let line: Int
    let column: Int
    var domain = "EncodingMacros"
    var severity = DiagnosticSeverity.error
    var highlight: String?
    var note: (message: String, line: Int, column: Int)?

    var specification: DiagnosticSpec {
        DiagnosticSpec(
            id: MessageID(domain: domain, id: id), message: message, line: line, column: column, severity: severity, highlights: highlight.map { [$0] },
            notes: note.map { [NoteSpec(message: $0.message, line: $0.line, column: $0.column)] } ?? [])
    }
}

private struct Expansion: CustomTestStringConvertible, Sendable {
    let testDescription: String
    var owner = ""
    let attribute: String
    let declaration: String
    var extensions: [String] = []
    var findings: [Finding] = []
    var conformances: [String: [String]] = [:]
    var system: String?

    var macros: [String: MacroSpec] {
        func requested(by name: String, _ standard: String...) -> [TypeSyntax] { (conformances[name] ?? standard).map { type in TypeSyntax(IdentifierTypeSyntax(name: .identifier(type))) } }
        return [
            "CaseDescription": MacroSpec(type: CaseDescriptionMacro.self, conformances: requested(by: "CaseDescription", "CustomStringConvertible")),
            "DefaultedCodable": MacroSpec(type: DefaultedCodableMacro.self, conformances: requested(by: "DefaultedCodable", "Decodable", "Encodable")),
            "DomainError": MacroSpec(type: DomainErrorMacro.self, conformances: requested(by: "DomainError", "DomainError")),
            "TaggedCodable": MacroSpec(type: TaggedCodableMacro.self, conformances: requested(by: "TaggedCodable", "Encodable", "Decodable")),
            "TaggedDecodable": MacroSpec(type: TaggedCodableMacro.self, conformances: requested(by: "TaggedDecodable", "Decodable")),
            "TaggedEncodable": MacroSpec(type: TaggedCodableMacro.self, conformances: requested(by: "TaggedEncodable", "Encodable"))
        ]
    }
}

// --- [EXPANSIONS]

private let expansions = [
    Expansion(
        testDescription: "a tag of the inactive branch collides with nothing, and a stated conformance is not repeated", attribute: "@Encoding::TaggedCodable(cases: .capitalized)\n",
        declaration: conditionalTag,
        extensions: [
            """
            nonisolated extension Event: Swift::Decodable {
                func encode(to __macro_local_7encoderfMu_: any Swift::Encoder) throws(any Swift::Error) {
                    var __macro_local_6fieldsfMu_ = __macro_local_7encoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    switch self {
                    case .open:
                        try __macro_local_6fieldsfMu_.encode("Open", forKey: "_tag")
                    }
                }
                init(from __macro_local_7decoderfMu_: any Swift::Decoder) throws(any Swift::Error) {
                    let __macro_local_6fieldsfMu0_ = try __macro_local_7decoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    let __macro_local_3tagfMu_ = try __macro_local_6fieldsfMu0_.decode(Swift::String.self, forKey: "_tag")
                    switch __macro_local_3tagfMu_ {
                    case "Open":
                        self = .open
                    default:
                        throw Swift::DecodingError.dataCorruptedError(forKey: "_tag", in: __macro_local_6fieldsfMu0_, debugDescription: "\\(__macro_local_3tagfMu_) is not a valid \\(Self.self)")
                    }
                }
            }
            """
        ], conformances: ["TaggedCodable": ["Decodable"]], system: "macOS"),
    Expansion(
        testDescription: "a key renamed in the inactive branch alone keeps its field, and an unlisted field is left out", attribute: "@DefaultedCodable\n",
        declaration: """
            struct Renamed {
                enum CodingKeys: String, CodingKey {
                    #if os(Linux)
                    case speed = "velocity"
                    #else
                    case speed = "pace"
                    #endif
                }
                var speed = 1.0
                var ignored = false
            }
            """,
        extensions: [
            """
            nonisolated extension Renamed: Swift::Decodable, Swift::Encodable {
                init(from __macro_local_7decoderfMu_: any Swift::Decoder) throws(any Swift::Error) {
                    let __macro_local_6fieldsfMu_ = try __macro_local_7decoderfMu_.container(keyedBy: CodingKeys.self)
                    if __macro_local_6fieldsfMu_.contains(.speed) {
                        self.speed = try __macro_local_6fieldsfMu_.decode(forKey: .speed)
                    }
                }
                func encode(to __macro_local_7encoderfMu_: any Swift::Encoder) throws(any Swift::Error) {
                    var __macro_local_6fieldsfMu0_ = __macro_local_7encoderfMu_.container(keyedBy: CodingKeys.self)
                    try __macro_local_6fieldsfMu0_.encode(self.speed, forKey: .speed)
                }
            }
            """
        ], system: "Linux"),
    Expansion(
        testDescription: "a condition the compiler warns of expands its fallback", attribute: "@TaggedEncodable\n",
        declaration: """
            enum Event {
                #if _endian(other)
                case open
                #else
                case shut
                #endif
            }
            """,
        extensions: [
            """
            nonisolated extension Event: Swift::Encodable {
                func encode(to __macro_local_7encoderfMu_: any Swift::Encoder) throws(any Swift::Error) {
                    var __macro_local_6fieldsfMu_ = __macro_local_7encoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    switch self {
                    case .shut:
                        try __macro_local_6fieldsfMu_.encode("shut", forKey: "_tag")
                    }
                }
            }
            """
        ],
        findings: [
            Finding(
                id: "IfConfigDiagnostic", message: "unknown endianness for build configuration '_endian' (must be 'big' or 'little')", line: 3, column: 5, domain: "SwiftIfConfig", severity: .warning,
                highlight: "#if")
        ], system: "Linux"),
    Expansion(
        testDescription: "tags differing in case are distinct", attribute: "@TaggedEncodable ", declaration: "enum Event { case open, Open }",
        extensions: [
            """
            nonisolated extension Event: Swift::Encodable {
                func encode(to __macro_local_7encoderfMu_: any Swift::Encoder) throws(any Swift::Error) {
                    var __macro_local_6fieldsfMu_ = __macro_local_7encoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    switch self {
                    case .open:
                        try __macro_local_6fieldsfMu_.encode("open", forKey: "_tag")
                    case .Open:
                        try __macro_local_6fieldsfMu_.encode("Open", forKey: "_tag")
                    }
                }
            }
            """
        ]),
    Expansion(
        testDescription: "an overload that is no witness leaves the writer to the macro", attribute: "@TaggedEncodable ",
        declaration: "enum Event { case open; static func encode(to encoder: any Encoder) {} }",
        extensions: [
            """
            nonisolated extension Event: Swift::Encodable {
                func encode(to __macro_local_7encoderfMu_: any Swift::Encoder) throws(any Swift::Error) {
                    var __macro_local_6fieldsfMu_ = __macro_local_7encoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    switch self {
                    case .open:
                        try __macro_local_6fieldsfMu_.encode("open", forKey: "_tag")
                    }
                }
            }
            """
        ]),
    Expansion(
        testDescription: "a fileprivate nested type is reached by its full name", owner: "extension Outer { ", attribute: "@DomainError ", declaration: "fileprivate enum Failure { case ended } }",
        extensions: [
            """
            nonisolated extension Outer.Failure: Encoding::DomainError {
                static var errorDomain: Swift::String {
                    "Outer.Failure"
                }
                var reason: Encoding::ErrorReason {
                    switch self {
                    case .ended:
                        Encoding::ErrorReason("ended")
                    }
                }
            }
            """
        ]),
    Expansion(
        testDescription: "a written reader is kept beside the generated writer, whose names miss the default's", attribute: "@TaggedCodable\n",
        declaration: """
            enum Sample {
                case named(value: Int = fields)
                init(from decoder: any Decoder) throws { self = .named() }
            }
            """,
        extensions: [
            """
            nonisolated extension Sample {
                func encode(to __macro_local_7encoderfMu_: any Swift::Encoder) throws(any Swift::Error) {
                    var __macro_local_6fieldsfMu_ = __macro_local_7encoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    switch self {
                    case .named(let __macro_local_5valuefMu_):
                        try __macro_local_6fieldsfMu_.encode("named", forKey: "_tag")
                        try __macro_local_6fieldsfMu_.encode(__macro_local_5valuefMu_, forKey: "value")
                    }
                }
            }
            """
        ], conformances: ["TaggedCodable": []]),
    Expansion(
        testDescription: "only a parameter some payload holds is constrained", attribute: "@TaggedCodable ", declaration: "enum Entry<Value, Phantom> { case entry(value: Value) }",
        extensions: [
            """
            nonisolated extension Entry: Swift::Encodable where Value: Swift::Encodable {
                func encode(to __macro_local_7encoderfMu_: any Swift::Encoder) throws(any Swift::Error) {
                    var __macro_local_6fieldsfMu_ = __macro_local_7encoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    switch self {
                    case .entry(let __macro_local_5valuefMu_):
                        try __macro_local_6fieldsfMu_.encode("entry", forKey: "_tag")
                        try __macro_local_6fieldsfMu_.encodeIfPresent(__macro_local_5valuefMu_, forKey: "value")
                    }
                }
            }
            """,
            """
            nonisolated extension Entry: Swift::Decodable where Value: Swift::Decodable {
                init(from __macro_local_7decoderfMu_: any Swift::Decoder) throws(any Swift::Error) {
                    let __macro_local_6fieldsfMu0_ = try __macro_local_7decoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    let __macro_local_3tagfMu_ = try __macro_local_6fieldsfMu0_.decode(Swift::String.self, forKey: "_tag")
                    switch __macro_local_3tagfMu_ {
                    case "entry":
                        self = try .entry(value: __macro_local_6fieldsfMu0_.decode(forKey: "value", as: (Value).self))
                    default:
                        throw Swift::DecodingError.dataCorruptedError(forKey: "_tag", in: __macro_local_6fieldsfMu0_, debugDescription: "\\(__macro_local_3tagfMu_) is not a valid \\(Self.self)")
                    }
                }
            }
            """
        ]),
    Expansion(
        testDescription: "coding keys stand clear of the constraint their coders need", attribute: "@DefaultedCodable ", declaration: "struct Record<T> { @Seconds var span: T }",
        extensions: [
            """
            nonisolated extension Record {
                private enum CodingKeys: Swift::CodingKey {
                    case span
                }
            }
            """,
            """
            nonisolated extension Record where T: Encoding::SecondsCodable {
                init(from __macro_local_7decoderfMu_: any Swift::Decoder) throws(any Swift::Error) {
                    let __macro_local_6fieldsfMu_ = try __macro_local_7decoderfMu_.container(keyedBy: CodingKeys.self)
                    self._span = try __macro_local_6fieldsfMu_.decode(Encoding::Seconds<T>.self, forKey: .span)
                }
                func encode(to __macro_local_7encoderfMu_: any Swift::Encoder) throws(any Swift::Error) {
                    var __macro_local_6fieldsfMu0_ = __macro_local_7encoderfMu_.container(keyedBy: CodingKeys.self)
                    try __macro_local_6fieldsfMu0_.encode(self._span, forKey: .span)
                }
            }
            """
        ], conformances: ["DefaultedCodable": []]),
    Expansion(
        testDescription: "a static reason and an instance domain are no witnesses", attribute: "@DomainError ",
        declaration: "enum Failure: AggregateError { static var reason = 1; var errorDomain: String { \"\" }; case ended, aggregate([Self]) }",
        extensions: [
            """
            nonisolated extension Failure {
                static var errorDomain: Swift::String {
                    "Failure"
                }
                var reason: Encoding::ErrorReason {
                    switch self {
                    case .ended:
                        Encoding::ErrorReason("ended")
                    case .aggregate(let __macro_local_5valuefMu_):
                        Encoding::ErrorReason("aggregate", aggregating: __macro_local_5valuefMu_)
                    }
                }
            }
            """
        ], conformances: ["DomainError": []]),
    Expansion(
        testDescription: "a description holds each payload in order", attribute: "@CaseDescription ", declaration: "enum Resource { case commandQueue, texture(width: Int, height: Int) }",
        extensions: [
            """
            nonisolated extension Resource: Swift::CustomStringConvertible {
                var description: Swift::String {
                    let reason: Encoding::ErrorReason = switch self {
                    case .commandQueue:
                        Encoding::ErrorReason("commandQueue")
                    case .texture(width: let __macro_local_5valuefMu_, height: let __macro_local_5valuefMu0_):
                        Encoding::ErrorReason("texture", [__macro_local_5valuefMu_, __macro_local_5valuefMu0_])
                    }
                    return reason.description
                }
            }
            """
        ])
]

// --- [REFUSALS]

private let refusals = [
    Expansion(
        testDescription: "a tag of the active branch collides", attribute: "@Encoding::TaggedCodable(cases: .capitalized)\n", declaration: conditionalTag,
        findings: [Finding(id: "duplicateTag", message: "Tag 'Open' names more than one case", line: 5, column: 10, highlight: "Open", note: ("First use of 'Open'", 3, 10))], system: "Linux"),
    Expansion(
        testDescription: "an import nobody can resolve", attribute: "@TaggedEncodable\n",
        declaration: "enum Event {\n    #if canImport(Foundation)\n    case open\n    #else\n    case shut\n    #endif\n}",
        findings: [Finding(id: "Error", message: "canImportUnavailable", line: 3, column: 5, domain: "SwiftDiagnostics", highlight: "#if")], system: "Linux"),
    Expansion(
        testDescription: "a condition without a configuration", attribute: "@TaggedEncodable\n", declaration: "enum Event {\n    #if os(Linux)\n    case open\n    #endif\n}",
        findings: [Finding(id: "missingConfiguration", message: "Conditional declarations require a build configuration", line: 3, column: 5)]),
    Expansion(
        testDescription: "a payload under the tag's key, placed by UTF-8 column", attribute: "@TaggedCodable\n",
        declaration: "enum Event {\n    #if os(Linux)\n    case unused(value: Int)\n    #endif\n    case play(café: Int, _tag: Bool)\n}",
        findings: [Finding(id: "duplicateKey", message: "Case 'play' writes key '_tag' twice", line: 6, column: 27, highlight: "_tag", note: ("First use of '_tag'", 1, 1))], system: "macOS"),
    Expansion(
        testDescription: "a tagged struct", attribute: "@TaggedCodable ", declaration: "struct Window {}",
        findings: [Finding(id: "invalidDeclaration", message: "@TaggedCodable can only be attached to an enum", line: 1, column: 1)]),
    Expansion(
        testDescription: "an error struct", attribute: "@DomainError ", declaration: "struct Window {}",
        findings: [Finding(id: "invalidDeclaration", message: "@DomainError can only be attached to an enum", line: 1, column: 1)]),
    Expansion(
        testDescription: "a defaulted enum", attribute: "@DefaultedCodable ", declaration: "enum Event { case open }",
        findings: [Finding(id: "invalidDeclaration", message: "@DefaultedCodable can only be attached to a struct", line: 1, column: 1)]),
    Expansion(
        testDescription: "a private nested type", owner: "struct Outer { ", attribute: "@DomainError ", declaration: "private enum Failure { case ended } }",
        findings: [Finding(id: "nestedPrivate", message: "@DomainError on a nested type needs at least fileprivate access", line: 1, column: 29)]),
    Expansion(
        testDescription: "a type nested in a private one", owner: "struct Outer { private struct Middle { ", attribute: "@DomainError ", declaration: "enum Failure { case ended } } }",
        findings: [Finding(id: "nestedPrivate", message: "@DomainError on a nested type needs at least fileprivate access", line: 1, column: 16)]),
    Expansion(
        testDescription: "an overloaded case", attribute: "@TaggedCodable ", declaration: "enum Event { case open(id: Int), open(name: String) }",
        findings: [Finding(id: "duplicateTag", message: "Tag 'open' names more than one case", line: 1, column: 49, highlight: "open", note: ("First use of 'open'", 1, 34))]),
    Expansion(
        testDescription: "a payload under a stated tag key", attribute: #"@TaggedCodable(tag: "kind") "#, declaration: "enum Event { case open(kind: Int) }",
        findings: [Finding(id: "duplicateKey", message: "Case 'open' writes key 'kind' twice", line: 1, column: 52, highlight: "kind", note: ("First use of 'kind'", 1, 21))]),
    Expansion(
        testDescription: "a payload under a tag key written in escapes", attribute: ##"@TaggedCodable(tag: #"\#u{5f}tag"#) "##, declaration: "enum Event { case open(_tag: Int) }",
        findings: [Finding(id: "duplicateKey", message: "Case 'open' writes key '_tag' twice", line: 1, column: 60, highlight: "_tag", note: ("First use of '_tag'", 1, 21))]),
    Expansion(
        testDescription: "a tag key out of a variable", attribute: "@TaggedCodable(tag: key) ", declaration: "enum Event { case open }",
        findings: [Finding(id: "invalidTag", message: "The tag key must be a string literal", line: 1, column: 21)]),
    Expansion(
        testDescription: "a casing out of a variable", attribute: "@TaggedCodable(cases: casing) ", declaration: "enum Event { case open }",
        findings: [Finding(id: "invalidCasing", message: "The casing must be .declared or .capitalized", line: 1, column: 23)]),
    Expansion(
        testDescription: "a default no key can miss", attribute: "@TaggedCodable ", declaration: "enum Event { case retry(Int = 3) }",
        findings: [Finding(id: "anonymousDefault", message: "A defaulted payload needs a field name", line: 1, column: 44)]),
    Expansion(
        testDescription: "a field bound by a tuple", attribute: "@DefaultedCodable ", declaration: "struct Policy { var (low, high) = (0, 1) }",
        findings: [Finding(id: "unsupportedPattern", message: "Each field needs a name of its own", line: 1, column: 39)])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct EncodingMacrosTests {
    @Test(arguments: expansions + refusals) private func addsItsExtensionsOrNamesTheFault(expansion: Expansion) {
        assertMacroExpansion(
            expansion.owner + expansion.attribute + expansion.declaration, expandedSource: ([expansion.owner + expansion.declaration] + expansion.extensions).joined(separator: "\n\n"),
            diagnostics: expansion.findings.map(\.specification), macroSpecs: expansion.macros,
            buildConfiguration: expansion.system.map { system in StaticBuildConfiguration(targetOSs: [system], languageVersion: VersionTuple(6), compilerVersion: VersionTuple(6, 5)) })
    }
}
