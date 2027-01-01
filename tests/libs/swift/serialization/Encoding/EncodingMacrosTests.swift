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

private struct Expansion: CustomTestArgumentEncodable, CustomTestStringConvertible {
    let testDescription: String
    var owner = ""
    let attribute: String
    let declaration: String
    var extensions: [String] = []
    var diagnostics: @Sendable () -> [DiagnosticSpec] = { [] }
    var conformances: [String]?
    var system: String?

    func encodeTestArgument(to encoder: some Encoder) throws { try testDescription.encode(to: encoder) }

    var macros: [String: MacroSpec] {
        func requested(_ standard: String...) -> [TypeSyntax] { (conformances ?? standard).map { type in TypeSyntax(IdentifierTypeSyntax(name: .identifier(type))) } }
        return [
            "CaseDescription": MacroSpec(type: CaseDescriptionMacro.self, conformances: requested("CustomStringConvertible")),
            "DefaultedCodable": MacroSpec(type: DefaultedCodableMacro.self, conformances: requested("Decodable", "Encodable")),
            "DomainError": MacroSpec(type: DomainErrorMacro.self, conformances: requested("DomainError")), "Other": MacroSpec(type: TaggedCodableMacro.self),
            "TaggedCodable": MacroSpec(type: TaggedCodableMacro.self, conformances: requested("Encodable", "Decodable")),
            "TaggedDecodable": MacroSpec(type: TaggedCodableMacro.self, conformances: requested("Decodable")),
            "TaggedEncodable": MacroSpec(type: TaggedCodableMacro.self, conformances: requested("Encodable"))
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
        ], conformances: ["Decodable"], system: "macOS"),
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
        diagnostics: {
            [
                DiagnosticSpec(
                    id: MessageID(domain: "SwiftIfConfig", id: "IfConfigDiagnostic"), message: "unknown endianness for build configuration '_endian' (must be 'big' or 'little')", line: 3, column: 5,
                    severity: .warning, highlights: ["other"])
            ]
        }, system: "Linux"),
    Expansion(
        testDescription: "tags differing in case are distinct", attribute: "@TaggedEncodable ", declaration: "enum Event {\n    case open, Open\n}",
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
        declaration: "enum Event {\n    case open\n    static func encode(to encoder: any Encoder) {}\n}",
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
        testDescription: "a fileprivate nested type is reached by its full name", owner: "extension Outer {\n    ", attribute: "@DomainError ",
        declaration: "fileprivate enum Failure {\n        case ended\n    }\n}",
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
                    case .named(value: let __macro_local_5valuefMu_):
                        try __macro_local_6fieldsfMu_.encode("named", forKey: "_tag")
                        try __macro_local_6fieldsfMu_.encode(__macro_local_5valuefMu_, forKey: "value")
                    }
                }
            }
            """
        ], conformances: []),
    Expansion(
        testDescription: "projections, module selections, metatypes and functions impose no value constraint", attribute: "@TaggedEncodable ",
        declaration: "enum Entry<Value, Identifier> {\n    case register(type: Box<Value>.Type, make: () -> Value, key: Value.ID, id: Other::Identifier)\n}",
        extensions: [
            """
            nonisolated extension Entry: Swift::Encodable {
                func encode(to __macro_local_7encoderfMu_: any Swift::Encoder) throws(any Swift::Error) {
                    var __macro_local_6fieldsfMu_ = __macro_local_7encoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    switch self {
                    case .register(type: let __macro_local_5valuefMu_, make: let __macro_local_5valuefMu0_, key: let __macro_local_5valuefMu1_, id: let __macro_local_5valuefMu2_):
                        try __macro_local_6fieldsfMu_.encode("register", forKey: "_tag")
                        try __macro_local_6fieldsfMu_.encodeIfPresent(__macro_local_5valuefMu_, forKey: "type")
                        try __macro_local_6fieldsfMu_.encodeIfPresent(__macro_local_5valuefMu0_, forKey: "make")
                        try __macro_local_6fieldsfMu_.encodeIfPresent(__macro_local_5valuefMu1_, forKey: "key")
                        try __macro_local_6fieldsfMu_.encodeIfPresent(__macro_local_5valuefMu2_, forKey: "id")
                    }
                }
            }
            """
        ], conformances: ["Swift::Encodable"]),
    Expansion(
        testDescription: "generic arguments in member types survive an unrelated initializer", attribute: "@TaggedCodable ",
        declaration: "enum Entry<Value, T, U, V, Phantom> {\n    case entry(value: Value, id: Box<T>.ID, item: Outer<U>.Payload<V>)\n    init(from: Int) {}\n}",
        extensions: [
            """
            nonisolated extension Entry: Swift::Encodable where Value: Swift::Encodable, T: Swift::Encodable, U: Swift::Encodable, V: Swift::Encodable {
                func encode(to __macro_local_7encoderfMu_: any Swift::Encoder) throws(any Swift::Error) {
                    var __macro_local_6fieldsfMu_ = __macro_local_7encoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    switch self {
                    case .entry(value: let __macro_local_5valuefMu_, id: let __macro_local_5valuefMu0_, item: let __macro_local_5valuefMu1_):
                        try __macro_local_6fieldsfMu_.encode("entry", forKey: "_tag")
                        try __macro_local_6fieldsfMu_.encodeIfPresent(__macro_local_5valuefMu_, forKey: "value")
                        try __macro_local_6fieldsfMu_.encodeIfPresent(__macro_local_5valuefMu0_, forKey: "id")
                        try __macro_local_6fieldsfMu_.encodeIfPresent(__macro_local_5valuefMu1_, forKey: "item")
                    }
                }
            }
            """,
            """
            nonisolated extension Entry: Swift::Decodable where Value: Swift::Decodable, T: Swift::Decodable, U: Swift::Decodable, V: Swift::Decodable {
                init(from __macro_local_7decoderfMu_: any Swift::Decoder) throws(any Swift::Error) {
                    let __macro_local_6fieldsfMu0_ = try __macro_local_7decoderfMu_.container(keyedBy: Encoding::StringCodingKey.self)
                    let __macro_local_3tagfMu_ = try __macro_local_6fieldsfMu0_.decode(Swift::String.self, forKey: "_tag")
                    switch __macro_local_3tagfMu_ {
                    case "entry":
                        self = try .entry(value: __macro_local_6fieldsfMu0_.decode(forKey: "value", as: (Value).self), id: __macro_local_6fieldsfMu0_.decode(forKey: "id", as: (Box<T>.ID).self), item: __macro_local_6fieldsfMu0_.decode(forKey: "item", as: (Outer<U>.Payload<V>).self))
                    default:
                        throw Swift::DecodingError.dataCorruptedError(forKey: "_tag", in: __macro_local_6fieldsfMu0_, debugDescription: "\\(__macro_local_3tagfMu_) is not a valid \\(Self.self)")
                    }
                }
            }
            """
        ]),
    Expansion(
        testDescription: "coding keys stand clear of the constraint their coders need", attribute: "@DefaultedCodable ", declaration: "struct Record<T> {\n    @Seconds var span: T\n}",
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
        ], conformances: []),
    Expansion(
        testDescription: "a static reason and an instance domain are no witnesses", attribute: "@DomainError ",
        declaration: "enum Failure: AggregateError {\n    static var reason = 1\n    var errorDomain: String { \"\" }\n    case ended, aggregate([Self])\n}",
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
                var errors: [Self] {
                    switch self {
                    case .aggregate(let errors):
                        errors
                    default:
                        [self]
                    }
                }
            }
            """
        ], conformances: []),
    Expansion(
        testDescription: "a labelled aggregate is ordinary data", attribute: "@DomainError ", declaration: "enum Failure {\n    case aggregate(children: [Self])\n}",
        extensions: [
            """
            nonisolated extension Failure: Encoding::DomainError {
                static var errorDomain: Swift::String {
                    "Failure"
                }
                var reason: Encoding::ErrorReason {
                    switch self {
                    case .aggregate(children: let __macro_local_5valuefMu_):
                        Encoding::ErrorReason("aggregate", [__macro_local_5valuefMu_])
                    }
                }
            }
            """
        ]),
    Expansion(
        testDescription: "a description holds each payload in order", attribute: "@CaseDescription ", declaration: "enum Resource {\n    case commandQueue, texture(width: Int, height: Int)\n}",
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

private let openEvent = "enum Event {\n    case open\n}"
private let privateOwner = "struct Outer { private struct Middle { "

private func conflict(_ name: String, in owner: String? = nil, at location: (line: Int, column: Int), first: (line: Int, column: Int), originatorLine: UInt = #line) -> @Sendable () -> [DiagnosticSpec]
{
    {
        let (id, message) =
            switch owner {
            case let owner?: ("duplicateKey", "Case '\(owner)' writes key '\(name)' twice")
            case nil: ("duplicateTag", "Tag '\(name)' names more than one case")
            }
        let note = NoteSpec(message: "First use of '\(name)'", line: first.line, column: first.column, originatorLine: originatorLine)
        return [
            DiagnosticSpec(
                id: MessageID(domain: "EncodingMacros", id: id), message: message, line: location.line, column: location.column, highlights: [name], notes: [note], originatorLine: originatorLine)
        ]
    }
}

private let refusals = [
    Expansion(
        testDescription: "a conditional expression reports its Boolean replacement", attribute: "@TaggedEncodable\n", declaration: "enum Event {\n    #if 1\n    case open\n    #endif\n}",
        diagnostics: {
            [
                DiagnosticSpec(
                    id: MessageID(domain: "SwiftIfConfig", id: "IfConfigDiagnostic"), message: "'1' is not a valid conditional compilation expression, use 'true'", line: 3, column: 5,
                    highlights: ["1"], fixIts: [FixItSpec(message: "replace with Boolean literal 'true'")])
            ]
        }, system: "Linux"),
    Expansion(
        testDescription: "an unknown qualified tag", attribute: "@Encoding::Other ", declaration: openEvent,
        diagnostics: {
            [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "invalidAttribute"), message: "Unknown tagged coding attribute '@Other'", line: 1, column: 12, highlights: ["Other"])]
        }),
    Expansion(
        testDescription: "a case description on a struct", attribute: "@CaseDescription ", declaration: "struct Window {}",
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "invalidDeclaration"), message: "@CaseDescription can only be attached to an enum", line: 1, column: 1)] }),
    Expansion(
        testDescription: "a private nested description", owner: "struct Outer { ", attribute: "@CaseDescription ", declaration: "private enum Resource {\n        case texture\n    }\n}",
        diagnostics: {
            [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "nestedPrivate"), message: "@CaseDescription on a nested type needs at least fileprivate access", line: 1, column: 33)]
        }),
    Expansion(
        testDescription: "a tag of the active branch collides", attribute: "@Encoding::TaggedCodable(cases: .capitalized)\n", declaration: conditionalTag,
        diagnostics: conflict("Open", at: (5, 10), first: (3, 10)), system: "Linux"),
    Expansion(
        testDescription: "an import nobody can resolve", attribute: "@TaggedEncodable\n",
        declaration: "enum Event {\n    #if canImport(Foundation)\n    case open\n    #else\n    case shut\n    #endif\n}",
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "SwiftDiagnostics", id: "Error"), message: "canImportUnavailable", line: 3, column: 5, highlights: ["canImport(Foundation)"])] },
        system: "Linux"),
    Expansion(
        testDescription: "a condition without a configuration", attribute: "@TaggedEncodable\n", declaration: "enum Event {\n    #if os(Linux)\n    case open\n    #endif\n}",
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "missingConfiguration"), message: "Conditional declarations require a build configuration", line: 3, column: 5)] }),
    Expansion(
        testDescription: "a payload under the tag's key, placed by UTF-8 column", attribute: "@TaggedCodable\n",
        declaration: "enum Event {\n    #if os(Linux)\n    case unused(value: Int)\n    #endif\n    case play(café: Int, _tag: Bool)\n}",
        diagnostics: conflict("_tag", in: "play", at: (6, 27), first: (1, 1)), system: "macOS"),
    Expansion(
        testDescription: "a tagged struct", attribute: "@TaggedCodable ", declaration: "struct Window {}",
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "invalidDeclaration"), message: "@TaggedCodable can only be attached to an enum", line: 1, column: 1)] }),
    Expansion(
        testDescription: "an error struct", attribute: "@DomainError ", declaration: "struct Window {}",
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "invalidDeclaration"), message: "@DomainError can only be attached to an enum", line: 1, column: 1)] }),
    Expansion(
        testDescription: "a defaulted enum", attribute: "@DefaultedCodable ", declaration: openEvent,
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "invalidDeclaration"), message: "@DefaultedCodable can only be attached to a struct", line: 1, column: 1)] }),
    Expansion(
        testDescription: "a private nested type", owner: "struct Outer { ", attribute: "@DomainError ", declaration: "private enum Failure {\n        case ended\n    }\n}",
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "nestedPrivate"), message: "@DomainError on a nested type needs at least fileprivate access", line: 1, column: 29)] }
    ),
    Expansion(
        testDescription: "a type nested in a private one", owner: privateOwner, attribute: "@DomainError ", declaration: "enum Failure {\n            case ended\n        }\n    }\n}",
        diagnostics: {
            [
                DiagnosticSpec(
                    id: MessageID(domain: "EncodingMacros", id: "nestedPrivate"), message: "@DomainError on a nested type needs at least fileprivate access", line: 1,
                    column: privateOwner.utf8.count + 1)
            ]
        }),
    Expansion(
        testDescription: "an overloaded case", attribute: "@TaggedCodable ", declaration: "enum Event { case open(id: Int), open(name: String)\n}",
        diagnostics: conflict("open", at: (1, 49), first: (1, 34))),
    Expansion(
        testDescription: "a payload under a stated tag key", attribute: #"@TaggedCodable(tag: "kind") "#, declaration: "enum Event { case open(kind: Int)\n}",
        diagnostics: conflict("kind", in: "open", at: (1, 52), first: (1, 21))),
    Expansion(
        testDescription: "a payload under a tag key written in escapes", attribute: ##"@TaggedCodable(tag: #"\#u{5f}tag"#) "##, declaration: "enum Event { case open(_tag: Int)\n}",
        diagnostics: conflict("_tag", in: "open", at: (1, 60), first: (1, 21))),
    Expansion(
        testDescription: "a tag key out of a variable", attribute: "@TaggedCodable(tag: key) ", declaration: openEvent,
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "invalidTag"), message: "The tag key must be a string literal", line: 1, column: 21)] }),
    Expansion(
        testDescription: "a casing out of a variable", attribute: "@TaggedCodable(cases: casing) ", declaration: openEvent,
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "invalidCasing"), message: "The casing must be .declared or .capitalized", line: 1, column: 23)] }),
    Expansion(
        testDescription: "a default no key can miss", attribute: "@TaggedCodable ", declaration: "enum Event { case retry(Int = 3)\n}",
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "anonymousDefault"), message: "A defaulted payload needs a field name", line: 1, column: 44)] }),
    Expansion(
        testDescription: "a field bound by a tuple", attribute: "@DefaultedCodable ", declaration: "struct Policy { var (low, high) = (0, 1)\n}",
        diagnostics: { [DiagnosticSpec(id: MessageID(domain: "EncodingMacros", id: "unsupportedPattern"), message: "Each field needs a name of its own", line: 1, column: 39)] })
]

// --- [TESTS] ---------------------------------------------------------------------------

struct EncodingMacrosTests {
    @Test(arguments: expansions + refusals) private func addsItsExtensionsOrNamesTheFault(expansion: Expansion) {
        assertMacroExpansion(
            expansion.owner + expansion.attribute + expansion.declaration, expandedSource: ([expansion.owner + expansion.declaration] + expansion.extensions).joined(separator: "\n\n"),
            diagnostics: expansion.diagnostics(), macroSpecs: expansion.macros,
            buildConfiguration: expansion.system.map { system in StaticBuildConfiguration(targetOSs: [system], languageVersion: VersionTuple(6), compilerVersion: VersionTuple(6, 5)) })
    }
}
