internal import Algorithms
internal import Carbon.OpenScripting
public import CasePaths
internal import CasePathsCore
public import CoreServices.AE
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
internal import OrderedCollections
internal import Privacy
internal import Processes
internal import Search

// --- [TYPES] ---------------------------------------------------------------------------

private enum Attribute: String {
    case name
    case code
    case type
    case list
    case optional
    case hidden
    case plural
    case inherits
    case extends
    case command
}

private enum Field: CodingKey {
    case name
    case code
    case parameters
    case types
    case list
    case enumerators
    case result
    case respondsTo
    case script
    case scriptCandidates
    case open
}

public struct ScriptingDictionary: Encodable, Sendable {
    public enum Activation: Sendable {
        case preserveForeground
        case allow
    }

    fileprivate enum Kind: String, CodingKey {
        case dictionary
        case suite
        case command
        case `class`
        case enumeration
        case enumerator
        case property
        case contents
        case element
        case parameter
        case result
        case synonym
        case type
        case classExtension = "class-extension"
        case recordType = "record-type"
        case valueType = "value-type"
        case directParameter = "direct-parameter"
        case respondsTo = "responds-to"

        var pluralSuffix: String? {
            switch self {
            case .class, .recordType, .valueType: "s"
            case .dictionary, .suite, .command, .enumeration, .enumerator, .property, .contents, .element, .parameter, .result, .synonym, .type, .classExtension, .directParameter, .respondsTo: nil
            }
        }
    }

    public enum Primitive: String, CaseIterable, Sendable {
        case any
        case alias
        case date
        case file
        case integer
        case specifier
        case text
        case type
        case fileSpecification = "file specification"
    }

    @CasePathable @dynamicMemberLookup public enum TypeName: Hashable, Comparable, ExpressibleByStringLiteral, Sendable {
        case primitive(Primitive)
        case named(String)

        public init(_ rawValue: String) { self = Primitive(rawValue: rawValue).map(Self.primitive) ?? .named(rawValue) }

        public init(stringLiteral value: String) { self.init(value) }

        public var rawValue: String {
            switch self {
            case .primitive(let primitive): primitive.rawValue
            case .named(let name): name
            }
        }

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct Term: Encodable, Hashable, Sendable {
        public let name: String
        public let code: FourCharCode
        public internal(set) var types: Set<TypeName> = []
        public internal(set) var isList = false
        public internal(set) var isOptional = false
        public internal(set) var members: [Self] = []
        public internal(set) var synonyms: [String] = []
        var codes: [FourCharCode] = []
        public internal(set) var isHidden = false
        var elements: [String] = []
        var respondsTo: [String] = []

        static func direct(_ type: (types: Set<TypeName>, list: Bool), optional: Bool = false) -> Self {
            Self(name: "direct", code: AEKeyword(keyDirectObject), types: type.types, isList: type.list, isOptional: optional)
        }

        fileprivate var isDirect: Bool { code == AEKeyword(keyDirectObject) }
        fileprivate var acceptsText: Bool { types.contains(.primitive(.text)) || types.contains(.primitive(.any)) }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var fields = encoder.container(keyedBy: Field.self)
            try fields.encode(name, forKey: .name)
            try fields.encode(code.codeString, forKey: .code)
            try fields.encodeIfPresent(respondsTo.isEmpty ? nil : respondsTo, forKey: .respondsTo)
        }
    }

    public struct Command: Encodable, Hashable, Sendable {
        public enum Query: CustomStringConvertible, Sendable {
            case name(String)
            case event(class: AEEventClass, id: AEEventID)
            case script

            public init?(eventCode: String) {
                switch UInt64(codeString: eventCode) {
                case let code?: self = .event(class: AEEventClass(truncatingIfNeeded: code >> 32), id: AEEventID(truncatingIfNeeded: code))
                case nil: return nil
                }
            }

            public var description: String {
                switch self {
                case .name(let name): name
                case .event(let eventClass, let eventID): UInt64(eventClass: eventClass, eventID: eventID).codeString
                case .script: "script command"
                }
            }
        }

        private struct ParameterSummary: Encodable {
            let name: String
            let code: String
            let types: [String]
            let list: Bool
            let optional: Bool
            let enumerators: [Term]

            init(_ parameter: Term) {
                name = parameter.name
                code = parameter.code.codeString
                types = parameter.types.sorted().map(\.rawValue)
                list = parameter.isList
                optional = parameter.isOptional
                enumerators = parameter.members
            }
        }

        private struct ResultSummary: Encodable {
            let types: [String]
            let list: Bool

            init(_ reply: Term) {
                types = reply.types.sorted().map(\.rawValue)
                list = reply.isList
            }
        }

        fileprivate static let language: [Self] = [
            Self(name: "get", eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData), parameters: [.direct(([.primitive(.specifier)], false))]),
            Self(
                name: "set", eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAESetData),
                parameters: [.direct(([.primitive(.specifier)], false)), Term(name: "to", code: AEKeyword(keyAEData), types: [.primitive(.any)])])
        ]

        fileprivate static let required: [Self] = [
            Self(name: "open", eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenDocuments), parameters: [.direct(([.primitive(.file)], true))]),
            Self(name: "open URL", eventClass: AEEventClass(kAEInternetSuite), eventID: AEEventID(kAEISGetURL), parameters: [.direct(([.primitive(.text)], false))]),
            Self(name: "print", eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEPrintDocuments), parameters: [.direct(([.primitive(.file)], true))]),
            Self(name: "reopen", eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication), parameters: []),
            Self(
                name: "quit", eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
                parameters: [Term(name: "saving", code: AEKeyword(keyAESaveOptions), types: [.primitive(.any)], isOptional: true)])
        ]

        public let name: String
        public let eventClass: AEEventClass
        public let eventID: AEEventID
        public let parameters: [Term]
        public internal(set) var result: Term?
        public internal(set) var synonyms: [String] = []
        public internal(set) var isHidden = false

        var code: UInt64 { UInt64(eventClass: eventClass, eventID: eventID) }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var fields = encoder.container(keyedBy: Field.self)
            try fields.encode(name, forKey: .name)
            try fields.encode(code.codeString, forKey: .code)
            try fields.encode(parameters.map(ParameterSummary.init), forKey: .parameters)
            try fields.encodeIfPresent(result.map(ResultSummary.init), forKey: .result)
        }
    }

    struct Scope: Sendable {
        let terms: [Term]
        let byName: [String: [Term]]
        let byCode: [FourCharCode: [Term]]
        let visibleNames: [String]

        init(_ terms: [Term]) {
            self.terms = terms
            byName = Self.index(terms, \.name, \.synonyms)
            byCode = Self.index(terms, \.code, \.codes)
            visibleNames = OrderedSet(terms.filter { term in !term.isHidden }.map(\.name)).elements
        }

        func matches(_ text: String) -> [Term]? { byName[text] ?? FourCharCode(codeString: text).flatMap { code in byCode[code] } }

        func accepts(_ arguments: Set<String>) -> Bool {
            let supplied = Set(arguments.compactMap { name in matches(name).flatMap { choices in choices.first.flatMap { first in choices.allSatisfy { $0.code == first.code } ? first.code : nil } } })
            return supplied.count == arguments.count && terms.allSatisfy { term in term.isOptional || term.isDirect || supplied.contains(term.code) }
        }

        private static func index<Key: Hashable>(_ terms: [Term], _ primary: (Term) -> Key, _ aliases: (Term) -> [Key]) -> [Key: [Term]] {
            let aliased: [(Key, [Term])] = terms.flatMap { (term: Term) -> [(Key, [Term])] in aliases(term).map { key in (key, [term]) } }
            return Dictionary(grouping: terms, by: primary).merging(Dictionary(aliased, uniquingKeysWith: +)) { kept, _ in kept }
        }
    }

    static let undeclared = Result { () throws(ApplicationError) in try Self(XMLDocument(rootElement: XMLElement(name: Kind.dictionary.rawValue))) }

    public let commands: [Command]
    public var scriptCandidates: [Command] { OrderedSet(scripts.joined()).elements }
    var isDynamic = false
    let types: Scope
    let properties: Scope
    let enumerators: Scope
    private let scripts: [[Command]]
    private let declarations: OrderedDictionary<Kind, [Term]>
    private let scopes: [FourCharCode: (members: Scope, elements: Scope)]
    private let enumerations: [String: Scope]

    public init(definition data: Data) throws(ApplicationError) { try self.init(ApplicationError.catching { try XMLDocument(data: data, options: .documentXInclude) }) }

    public init(contentsOf file: URL) throws(ApplicationError) { try self.init(ApplicationError.catching { try XMLDocument(contentsOf: file, options: .documentXInclude) }) }

    init?(ifPresent file: URL) throws(ApplicationError) {
        switch try ApplicationError.catching({ try file.ifPresent { try XMLDocument(contentsOf: file, options: .documentXInclude) } }) {
        case let document?: try self.init(document)
        case nil: return nil
        }
    }

    private init(_ document: XMLDocument) throws(ApplicationError) {
        let root: XMLElement =
            switch document.rootElement() {
            case let root? where root.dictionaryKind == .dictionary: root
            case .some, nil: throw .invalidDefinition
            }
        let dictionaries: [[XMLElement]] = sequence(first: [root]) { (level: [XMLElement]) -> [XMLElement]? in level.flatMap { dictionary in dictionary.elements(.dictionary) } }.prefix { level in
            !level.isEmpty
        }
        let suites: [XMLElement] = dictionaries.joined().flatMap { dictionary in dictionary.elements(.suite) }
        let children: [XMLElement] = suites.flatMap { (suite: XMLElement) -> [XMLElement] in (suite.children ?? []).compactMap { node in node as? XMLElement } }
        let kinds: [Kind?: [XMLElement]] = Dictionary(grouping: children, by: \.dictionaryKind)
        let enumerated: [(element: XMLElement, enumerators: [Term])] = kinds[.enumeration, default: []].map { enumeration in
            (enumeration, enumeration.elements(.enumerator).compactMap { item in item.term() })
        }
        let indexed: [(String, [Term])] = enumerated.compactMap { entry in entry.element[.name].map { name in (name, entry.enumerators) } }
        let enumerations: [String: Scope] = Dictionary(indexed, uniquingKeysWith: +).mapValues { terms in Scope(OrderedSet(terms).elements) }
        let typed = { (element: XMLElement) -> Term? in element.term(members: Self.enumerators(of: element.declared.types, in: enumerations).terms) }
        let properties = { (element: XMLElement) -> [Term] in (element.elements(.property) + element.elements(.contents)).compactMap(typed) }
        let composite = { (element: XMLElement) -> Term? in element.term(members: properties(element)) }
        let extended: [Term] = kinds[.classExtension, default: []].compactMap(composite)
        let extensions: [String: [Term]] = Dictionary(grouping: extended, by: \.name)
        let declared: [(term: Term, inherits: String?)] = kinds[.class, default: []].compactMap { element in composite(element).map { term in (term, element[.inherits]) } }
        let named = declared.keyed(by: \.term.name) { _, earlier, _ in earlier }
        let classes: [Term] = declared.map { root in
            let lineage: [Term] = sequence(first: (node: root, seen: Set([root.term.name]))) { step in
                step.node.inherits.flatMap { parent in named[parent] }.flatMap { next in step.seen.contains(next.term.name) ? nil : (node: next, seen: step.seen.union([next.term.name])) }
            }.flatMap { step in [step.node.term] + extensions[step.node.term.name, default: []] }
            return Term(
                name: root.term.name, code: root.term.code, members: OrderedSet(lineage.flatMap(\.members)).elements, synonyms: root.term.synonyms, codes: root.term.codes,
                isHidden: root.term.isHidden, elements: lineage.flatMap(\.elements), respondsTo: OrderedSet(lineage.flatMap(\.respondsTo)).elements)
        }
        let (recordTypes, valueTypes) = (kinds[.recordType, default: []].compactMap(composite), kinds[.valueType, default: []].compactMap(composite))
        let listed: OrderedDictionary<Kind, [Term]> = [
            .suite: suites.compactMap { suite in suite.term() }, .class: classes, .recordType: recordTypes, .valueType: valueTypes,
            .enumeration: enumerated.compactMap { entry in entry.element.term(members: entry.enumerators) }
        ]
        let parsed: [Command] = kinds[.command, default: []].compactMap { element in
            let direct = element.elements(.directParameter).map { parameter in Term.direct(parameter.declared, optional: parameter[flag: .optional]) }
            let parameters = OrderedSet(element.elements(.parameter).compactMap(typed)).elements + direct
            let result: Term? = element.elements(.result).first.map { reply in Term.direct(reply.declared) }
            return switch (element[.name], element.code(as: UInt64.self)) {
            case (let name?, let code?):
                Command(
                    name: name, eventClass: AEEventClass(truncatingIfNeeded: code >> 32), eventID: AEEventID(truncatingIfNeeded: code), parameters: parameters, result: result,
                    synonyms: element.elements(.synonym).compactMap { synonym in synonym[.name] }, isHidden: element[flag: .hidden])
            case (nil, _), (_, nil): nil
            }
        }
        let declarations = listed.mapValues { terms in OrderedSet(terms).elements }
        let typeTerms: [Term] = [Kind.class, .recordType, .valueType].flatMap { kind in declarations[kind, default: []] }
        let types = Scope(typeTerms)
        commands = OrderedSet(parsed).elements
        let scripting = commands.filter { command in command.parameters.contains { term in term.isDirect && term.acceptsText } }
        let standardScripts = scripting.filter { command in command.eventID == AEEventID(kAEDoScript) }
        let acceptsTextList = { (command: Command) in command.parameters.contains { term in !term.isDirect && term.isList && term.acceptsText } }
        scripts = [standardScripts.filter(acceptsTextList), scripting.filter(acceptsTextList), standardScripts]
        self.declarations = declarations
        self.types = types
        scopes = Dictionary(grouping: typeTerms, by: \.code).mapValues { terms in
            (members: Scope(terms.flatMap(\.members)), elements: Scope(terms.flatMap(\.elements).flatMap { name in types.byName[name] ?? [] }))
        }
        self.properties = Scope(OrderedSet([recordTypes, valueTypes, extended, declared.map(\.term)].joined().flatMap(\.members)).elements)
        enumerators = Scope(declarations[.enumeration, default: []].flatMap(\.members))
        self.enumerations = enumerations
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var listing = encoder.container(keyedBy: Kind.self)
        try listing.encode(commands.filter { command in !command.isHidden }, forKey: .command)
        try declarations.forEach { kind, terms in try listing.encode(terms.filter { term in !term.isHidden }, forKey: kind) }
        var derived = encoder.container(keyedBy: Field.self)
        try derived.encodeIfPresent(Result { () throws(ApplicationError) in try command(.script) }[case: \.success], forKey: .script)
        try derived.encode(scriptCandidates, forKey: .scriptCandidates)
        try derived.encodeIfPresent(commands.first { command in command.eventClass == AEEventClass(kCoreEventClass) && command.eventID == AEEventID(kAEOpenDocuments) }, forKey: .open)
    }
}

extension ScriptingDictionary {

    // --- [DEFINITIONS]

    private static let getScriptingDefinitionEventID = AEEventID(0x6773_6466)

    static func definition(of application: RunningApplication, by deadline: ContinuousClock.Instant?, prompting: Bool = false) async throws(ApplicationError) -> Data {
        let eventClass = AEEventClass(kASAppleScriptSuite)
        let eventID = getScriptingDefinitionEventID
        switch prompting {
        case true:
            let status: Permission.Status = try await application.automationStatus(eventClass: eventClass, eventID: eventID, prompting: true, by: deadline)
            try status.requireAutomation()
        case false: ()
        }
        let target = NSAppleEventDescriptor(processIdentifier: application.process.pid)
        return try await NSAppleEventDescriptor.send(.event(class: eventClass, id: eventID, target: target), to: application, by: deadline) { reply throws(ApplicationError) in
            switch reply.coerce(toDescriptorType: DescType(typeUTF8Text)) {
            case let text? where !text.data.isEmpty: text.data
            case .some, nil: throw .invalidDefinition
            }
        }
    }

    static func definition(terminology bundle: URL) async throws(ApplicationError) -> Data? {
        try await blocking { () throws(ApplicationError) in
            var copied: Unmanaged<CFData>?
            let status = unsafe OSACopyScriptingDefinitionFromURL(bundle as CFURL, Int32(kOSAModeNull), &copied)
            let definition = unsafe copied?.takeRetainedValue() as Data?
            return switch status {
            case noErr: definition
            case OSStatus(resNotFound): nil
            case let status: throw .osa(AppleEventStatus(status))
            }
        }
    }

    // --- [TERMS]

    static func resolve(_ name: String, in scopes: [Scope]) -> Result<Term, ApplicationError> {
        let named = scopes.firstNonNil { scope in scope.byName[name] } ?? []
        let code = FourCharCode(codeString: name)
        let terms = named.isEmpty ? code.flatMap { code in scopes.firstNonNil { scope in scope.byCode[code] } } ?? [] : named
        let matches = named.isEmpty ? [code].compactMap(\.self) : OrderedSet(named.map(\.code)).elements
        return SearchError.single(matches, subject: "term", query: name, candidates: OrderedSet(scopes.flatMap(\.visibleNames)).elements, named: \.codeString).map { code in
            Term(name: name, code: code, types: Set(terms.flatMap(\.types)), isList: terms.contains(where: \.isList))
        }.mapError(ApplicationError.unmatched)
    }

    static func name(of code: FourCharCode, in scopes: [Scope]) -> String {
        let unambiguous = { (term: Term) in scopes.firstNonNil { scope in scope.byName[term.name] }?.allSatisfy { candidate in candidate.code == term.code } == true }
        return scopes.firstNonNil { scope in scope.byCode[code] }?.first(where: unambiguous)?.name ?? code.codeString
    }

    private static func enumerators(of types: Set<TypeName>, in enumerations: [String: Scope]) -> Scope {
        let declared: [Scope] = types.sorted().compactMap { type in enumerations[type.rawValue] }
        return declared.count == 1 ? declared[0] : Scope(OrderedSet(declared.flatMap(\.terms)).elements)
    }

    func enumerators(of types: Set<TypeName>) -> Scope { Self.enumerators(of: types, in: enumerations) }

    func scope(_ code: FourCharCode?) -> [Scope] { [code.flatMap { code in scopes[code]?.members }, properties].compactMap(\.self) }

    func classes(in code: FourCharCode?) -> [Scope] { [code.flatMap { code in scopes[code]?.elements }, types, properties].compactMap(\.self) }

    func classCode(of value: AppleEventValue) -> FourCharCode? {
        switch value {
        case .text(let name), .type(let name), .specifier(class: let name, form: _, key: _, container: _): Self.resolve(name, in: [types])[case: \.success]?.code
        case .null: FourCharCode(cApplication)
        case .bool, .number, .list, .record, .enumerator, .date, .file, .opaque: nil
        }
    }

    // --- [COMMANDS]

    public func command(_ query: Command.Query, taking arguments: Set<String> = []) throws(ApplicationError) -> Command {
        let matching = { (matches: (Command) -> Bool) in
            let declared = commands.filter(matches)
            return [Command.language.filter(matches), declared, declared.isEmpty ? Command.required.filter(matches) : []]
        }
        let (named, kind, text): ([[Command]], String, String?) =
            switch query {
            case .name(let name): (matching { $0.name == name || $0.synonyms.contains(name) }, "command", query.description)
            case .event(let eventClass, let eventID): (matching { $0.eventClass == eventClass && $0.eventID == eventID }, "command", query.description)
            case .script: (scripts, query.description, nil)
            }
        let takes = { (command: Command) in Scope(command.parameters).accepts(arguments) }
        let found = named.lazy.map { $0.filter(takes) }.first { !$0.isEmpty } ?? []
        let subject = arguments.isEmpty ? kind : "\(kind) (\(arguments.sorted().joined(separator: ", ")))"
        return try SearchError.single(
            found, subject: subject, query: text,
            candidates: named.joined().isEmpty
                ? OrderedSet((Command.language + commands + Command.required).filter { command in takes(command) && !command.isHidden }.map(\.name)).elements
                : Scope(named.joined().flatMap(\.parameters)).visibleNames, named: \.code.codeString
        ).mapError(ApplicationError.unmatched).get()
    }

    package func send(
        _ resolved: Command, _ arguments: [String: AppleEventValue], to application: RunningApplication, by deadline: ContinuousClock.Instant?, activation: Activation = .preserveForeground
    ) async throws(ApplicationError) -> AppleEventValue {
        try await NSAppleEventDescriptor.send(
            event(resolved, arguments, to: application.process.pid, activation: activation), to: application, by: deadline,
            formatOffending: { object in
                switch Result(catching: { try JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601).encode(AppleEventValue(object, in: self)) }) {
                case .success(let data): String(validating: data, as: UTF8.self)
                case .failure(let error): error.localizedDescription
                }
            }, reading: { reply in AppleEventValue(reply, in: self) })
    }

    func event(_ resolved: Command, _ arguments: [String: AppleEventValue], to pid: pid_t, activation: Activation) throws(ApplicationError) -> sending NSAppleEventDescriptor {
        let scopes = [Scope(resolved.parameters)]
        let parameters: [(AEKeyword, NSAppleEventDescriptor)] = try arguments.sorted { left, right in left.key < right.key }.mapCollectingErrors { key, value throws(ApplicationError) in
            let term = try Self.resolve(key, in: scopes).get()
            return (term.code, try value.descriptor(as: term.types, in: self))
        }
        let event =
            switch resolved.parameters.contains(where: { $0.isDirect && !$0.isOptional }) {
            case true where !parameters.contains(where: { $0.0 == AEKeyword(keyDirectObject) }): throw ApplicationError.encodingFailed
            default:
                try NSAppleEventDescriptor.event(
                    class: resolved.eventClass, id: resolved.eventID, target: NSAppleEventDescriptor(processIdentifier: pid), parameters: parameters.requiringUniqueKeywords(),
                    attributes: [(AEKeyword(keySubjectAttr), .null())])
            }
        let direct = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
        return switch (activation, resolved.eventClass, resolved.eventID, direct?.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue, direct?.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue) {
        case (.preserveForeground, AEEventClass(kAEMiscStandards), AEEventID(kAEActivate), _, _),
            (.preserveForeground, AEEventClass(kAECoreSuite), AEEventID(kAESetData), FourCharCode(formPropertyID), FourCharCode(pIsFrontProcess)),
            (.preserveForeground, AEEventClass(kAECoreSuite), AEEventID(kAESetData), FourCharCode(formPropertyID), FourCharCode(pProperties))
        where event.paramDescriptor(forKeyword: AEKeyword(keyAEData))?.forKeyword(FourCharCode(pIsFrontProcess)) != nil: throw .activating
        default: event
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension XMLElement {
    fileprivate var dictionaryKind: ScriptingDictionary.Kind? { name.flatMap(ScriptingDictionary.Kind.init(rawValue:)) }
    fileprivate var declared: (types: Set<ScriptingDictionary.TypeName>, list: Bool) {
        let nodes = [self] + elements(.type)
        return (Set(nodes.compactMap { node in node[.type].map { raw in ScriptingDictionary.TypeName(raw) } }), nodes.contains { node in node[flag: .list] })
    }

    fileprivate subscript(_ name: Attribute) -> String? { attribute(forName: name.rawValue)?.stringValue }
    fileprivate subscript(flag name: Attribute) -> Bool { self[name].map { value in (value as NSString).boolValue } ?? false }

    fileprivate func elements(_ kind: ScriptingDictionary.Kind) -> [XMLElement] { elements(forName: kind.rawValue) }
    fileprivate func code<Code: FixedWidthInteger & UnsignedInteger>(as _: Code.Type = FourCharCode.self) -> Code? { self[.code].flatMap(Code.init(codeString:)) }

    fileprivate func term(members: [ScriptingDictionary.Term] = []) -> ScriptingDictionary.Term? {
        let (declared, synonyms) = (declared, elements(.synonym))
        let named = synonyms.compactMap { synonym in synonym[.name].map { name in (name: name, plural: synonym[.plural]) } }
        let identity: (name: String, code: FourCharCode)? =
            switch (self[.name], code(), dictionaryKind) {
            case (_, _, .classExtension): self[.extends].map { target in (name: target, code: 0) }
            case (let name?, let code?, _): (name, code)
            case (let name, let code, .contents?): (name ?? ScriptingDictionary.Kind.contents.rawValue, code ?? FourCharCode(pContents))
            case (nil, _, _), (_, nil, _): nil
            }
        return identity.map { identity in
            let plurals: [String] = ([(name: identity.name, plural: self[.plural])] + named).compactMap { entry in entry.plural ?? dictionaryKind?.pluralSuffix.map { suffix in entry.name + suffix } }
            return ScriptingDictionary.Term(
                name: identity.name, code: identity.code, types: declared.types, isList: declared.list, isOptional: self[flag: .optional], members: members, synonyms: named.map(\.name) + plurals,
                codes: synonyms.compactMap { synonym in synonym.code() }, isHidden: self[flag: .hidden], elements: elements(.element).compactMap { element in element[.type] },
                respondsTo: elements(.respondsTo).filter { command in !command[flag: .hidden] }.compactMap { command in command[.command] ?? command[.name] })
        }
    }
}
