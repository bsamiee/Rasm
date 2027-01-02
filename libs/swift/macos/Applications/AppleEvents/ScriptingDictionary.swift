internal import Algorithms
internal import Carbon.OpenScripting
public import CasePaths
public import CoreServices.AE
internal import Darwin
internal import Encoding
public import Foundation
internal import OrderedCollections
internal import Privacy
internal import Search

// --- [TYPES] ---------------------------------------------------------------------------

public struct ScriptingDictionary: Encodable, Sendable {
    public enum Activation: Sendable {
        case preserveForeground
        case allow
    }

    public enum Primitive: String, CaseIterable, Sendable {
        case any
        case alias
        case boolean
        case date
        case file
        case integer
        case number
        case point
        case real
        case record
        case rectangle
        case specifier
        case text
        case type
        case fileSpecification = "file specification"
        case locationSpecifier = "location specifier"
        case missingValue = "missing value"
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

    public struct Synonym<Code: Hashable & Sendable>: Hashable, Sendable {
        public let name: String?
        public let code: Code?
        public let plural: String?
        public let isHidden: Bool

        fileprivate var spelling: (name: String, code: Code, isHidden: Bool)? { name.flatMap { name in code.map { (name, $0, isHidden) } } }
    }

    public struct Term: Encodable, Hashable, Sendable {
        public fileprivate(set) var name: String
        public fileprivate(set) var code: FourCharCode
        public fileprivate(set) var scalarTypes: Set<TypeName> = []
        public fileprivate(set) var listTypes: Set<TypeName> = []
        public fileprivate(set) var isOptional = false
        public fileprivate(set) var members: [Self] = []
        public fileprivate(set) var alternatives: [Synonym<FourCharCode>] = []
        public fileprivate(set) var plural: String?
        public fileprivate(set) var id: String?
        public fileprivate(set) var inherits: String?
        public fileprivate(set) var isHidden = false
        public fileprivate(set) var elements: [String] = []
        public fileprivate(set) var respondsTo: [String] = []
        fileprivate var kind: Field = .parameter
        fileprivate var originalCode: FourCharCode?
        fileprivate var primaryCode: FourCharCode { originalCode ?? code }
        private var memberName: String { isContents ? Field.contents.rawValue : name }

        public var types: Set<TypeName> { listTypes.isEmpty ? scalarTypes : scalarTypes.union(listTypes) }
        public var isList: Bool { !listTypes.isEmpty }
        public var synonyms: [String] { alternatives.compactMap(\.name) + [plural].compactMap(\.self) + alternatives.compactMap(\.plural) }
        public var codes: [FourCharCode] { alternatives.compactMap(\.code) }
        public var isDirect: Bool { primaryCode == AEKeyword(keyDirectObject) }
        public var isContents: Bool { kind == .contents }

        func types(for value: AppleEventValue) -> Set<TypeName> {
            let choices = value.list == nil ? scalarTypes : listTypes
            return choices.isEmpty ? types : choices
        }

        fileprivate func selecting(_ synonym: Synonym<FourCharCode>) -> Self {
            synonym.spelling.map { spelling in
                var selected = self
                selected.originalCode = primaryCode
                selected.name = spelling.name
                selected.code = spelling.code
                selected.plural = synonym.plural
                selected.isHidden = isHidden || spelling.isHidden
                return selected
            } ?? self
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var fields = encoder.container(keyedBy: Field.self)
            let parameter = kind == .parameter || kind == .directParameter
            let typed = parameter || kind == .result
            try fields.encodeIfPresent(kind == .result ? nil : name, forKey: .name)
            try fields.encodeIfPresent(kind == .result ? nil : code.codeString, forKey: .code)
            try fields.encodeIfPresent(respondsTo.isEmpty ? nil : respondsTo, forKey: .respondsTo)
            try fields.encodeIfPresent(typed ? types.sorted().map(\.rawValue) : nil, forKey: .types)
            try fields.encodeIfPresent(typed ? isList : nil, forKey: .list)
            try fields.encodeIfPresent(parameter ? isOptional : nil, forKey: .optional)
            try fields.encodeIfPresent(parameter ? members : nil, forKey: .enumerators)
        }

        fileprivate static func direct(_ type: Primitive, list: Bool = false) -> Self {
            Self(name: Field.direct.rawValue, code: AEKeyword(keyDirectObject), scalarTypes: list ? [] : [.primitive(type)], listTypes: list ? [.primitive(type)] : [])
        }

        fileprivate func inheriting(in classes: Scope) -> Self {
            let lineage = sequence(first: (terms: [self], seen: Set([primaryCode]), overridden: Set<String>())) { step in
                let bases = step.terms.compactMap(\.inherits).uniqued()
                let parents = bases.flatMap { classes.matches($0) ?? [] }.filter { !step.seen.contains($0.primaryCode) }
                let names = step.terms.lazy.flatMap(\.members).map(\.memberName)
                return parents.isEmpty ? nil : (parents, step.seen.union(parents.lazy.map(\.primaryCode)), step.overridden.union(names))
            }
            let levels = Array(lineage)
            let visible = levels.lazy.flatMap { level in level.terms.lazy.flatMap(\.members).filter { !level.overridden.contains($0.memberName) } }
            var result = self
            result.members = OrderedSet(visible).elements
            result.elements = OrderedSet(levels.lazy.flatMap(\.terms).flatMap(\.elements)).elements
            result.respondsTo = OrderedSet(levels.lazy.flatMap(\.terms).flatMap(\.respondsTo)).elements
            return result
        }

        static func resolve(_ name: String, among terms: [Self], subject: String, fallback: FourCharCode? = nil, candidates: @autoclosure () -> [String]) -> Result<Self, ApplicationError> {
            switch terms.first {
            case nil: return fallback.map { .success(Self(name: name, code: $0, kind: .type)) } ?? .failure(.unmatched(SearchError(subject: subject, query: name, candidates: candidates())))
            case let term? where terms.count == 1: return .success(term)
            case let first?:
                let codes = OrderedSet(terms.lazy.map(\.code))
                return SearchError.single(codes, subject: subject, query: name, candidates: candidates(), named: \.codeString).map { _ in
                    var term = first
                    term.scalarTypes = Set(terms.lazy.flatMap(\.scalarTypes))
                    term.listTypes = Set(terms.lazy.flatMap(\.listTypes))
                    term.members = OrderedSet(terms.lazy.flatMap(\.members)).elements
                    term.alternatives = OrderedSet(terms.lazy.flatMap(\.alternatives)).elements
                    term.elements = OrderedSet(terms.lazy.flatMap(\.elements)).elements
                    term.respondsTo = OrderedSet(terms.lazy.flatMap(\.respondsTo)).elements
                    term.isOptional = terms.allSatisfy(\.isOptional)
                    term.isHidden = terms.allSatisfy(\.isHidden)
                    return term
                }.mapError(ApplicationError.unmatched)
            }
        }
    }

    public struct Command: Encodable, Hashable, Sendable {
        public enum Query: CustomStringConvertible, Hashable, Sendable {
            case name(String)
            case event(class: AEEventClass, id: AEEventID)
            case script

            public init?(eventCode: String) {
                switch UInt64(codeString: eventCode) {
                case let code?: self = .event(class: code.eventClass, id: code.eventID)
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

        fileprivate static let language: [Self] = [
            Self(name: "get", eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData), arguments: Scope([.direct(.specifier)])),
            Self(
                name: "set", eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAESetData),
                arguments: Scope([.direct(.specifier), Term(name: "to", code: AEKeyword(keyAEData), scalarTypes: [.primitive(.any)])]))
        ]

        fileprivate static let required: [Self] = [
            Self(name: "open", eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenDocuments), arguments: Scope([.direct(.file, list: true)])),
            Self(name: "open URL", eventClass: AEEventClass(kAEInternetSuite), eventID: AEEventID(kAEISGetURL), arguments: Scope([.direct(.text)])),
            Self(name: "print", eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEPrintDocuments), arguments: Scope([.direct(.file, list: true)])),
            Self(name: "reopen", eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication), arguments: Scope([])),
            Self(
                name: "quit", eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
                arguments: Scope([Term(name: "saving", code: AEKeyword(keyAESaveOptions), scalarTypes: [.primitive(.any)], isOptional: true)]))
        ]

        public fileprivate(set) var name: String
        public fileprivate(set) var eventClass: AEEventClass
        public fileprivate(set) var eventID: AEEventID
        fileprivate let arguments: Scope
        public fileprivate(set) var result: Term?
        public fileprivate(set) var alternatives: [Synonym<UInt64>] = []
        public fileprivate(set) var id: String?
        public fileprivate(set) var isHidden = false
        fileprivate var isEvent = false

        public var code: UInt64 { UInt64(eventClass: eventClass, eventID: eventID) }
        public var parameters: [Term] { arguments.terms }
        public var synonyms: [String] { alternatives.compactMap(\.name) }
        public var codes: [UInt64] { alternatives.compactMap(\.code) }

        fileprivate var queries: [(Query, Int?)] {
            let primary: [(Query, Int?)] = [(.name(name), nil), (.event(class: eventClass, id: eventID), nil)]
            let identifiers: [(Query, Int?)] = id == name ? [] : id.map { [(.name($0), nil)] } ?? []
            let variants = alternatives.indices.flatMap { index -> [(Query, Int?)] in
                let synonym = alternatives[index]
                let alternate = synonym.name.flatMap { $0 == name ? nil : Query.name($0) }
                let event = synonym.code.flatMap { $0 == code ? nil : Query.event(class: $0.eventClass, id: $0.eventID) }
                return [alternate, event].compacted().map { ($0, index) }
            }
            return primary + identifiers + variants
        }

        fileprivate func selecting(_ index: Int?) -> Self {
            index.flatMap { alternatives[$0].spelling }.map { spelling in
                var command = self
                command.name = spelling.name
                command.eventClass = spelling.code.eventClass
                command.eventID = spelling.code.eventID
                command.isHidden = isHidden || spelling.isHidden
                return command
            } ?? self
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var fields = encoder.container(keyedBy: Field.self)
            try fields.encode(name, forKey: .name)
            try fields.encode(code.codeString, forKey: .code)
            try fields.encode(parameters, forKey: .parameters)
            try fields.encodeIfPresent(result, forKey: .result)
        }

        private func match(_ name: String) -> Result<Term, ApplicationError>? {
            arguments.matches(name).map { Term.resolve(name, among: $0, subject: Field.parameter.rawValue, candidates: arguments.visibleNames) }
        }

        public func parameter(_ name: String) throws(ApplicationError) -> Term {
            try ApplicationError.require(match(name), or: .unmatched(SearchError(subject: Field.parameter.rawValue, query: name, candidates: arguments.visibleNames))).get()
        }

        fileprivate func taking(_ names: [String]) -> Result<Self, ApplicationError>? {
            let keywords: [Result<AEKeyword, ApplicationError>] = names.compactMap { match($0)?.map(\.primaryCode) }
            let supplied = Set(keywords.lazy.compactMap(\.success))
            return switch keywords.firstNonNil(\.failure) {
            case _ where keywords.count != names.count: nil
            case let ambiguity?: .failure(ambiguity)
            case nil where supplied.count == names.count && accepts(supplied, requiringDirect: false): .success(self)
            case nil: nil
            }
        }

        public func accepts(_ supplied: Set<AEKeyword>) -> Bool { supplied.allSatisfy { arguments.byCode[$0]?.first?.primaryCode == $0 } && accepts(supplied, requiringDirect: true) }

        private func accepts(_ supplied: Set<AEKeyword>, requiringDirect: Bool) -> Bool { parameters.allSatisfy { $0.isOptional || !requiringDirect && $0.isDirect || supplied.contains($0.code) } }
    }

    public struct Scope: Hashable, Sendable {
        fileprivate static let empty = Self([])

        public let terms: [Term]
        fileprivate let byName: [String: [Term]]
        fileprivate let byCode: [FourCharCode: [Term]]

        init(_ declarations: some Sequence<Term>) {
            let terms = OrderedSet(declarations).elements
            self.terms = terms
            let alternatives = terms.flatMap { term in term.alternatives.map { ($0, term.selecting($0)) } }
            let names = terms.lazy.flatMap { term in [term.id, term.plural].compacted().lazy.map { ($0, term) } }
            let aliases = alternatives.lazy.flatMap { synonym, term in [synonym.name, synonym.plural].compacted().lazy.map { ($0, term) } }
            let codes = alternatives.lazy.compactMap { synonym, term in synonym.code.map { code in (code, term) } }
            let alternateNames: [String: [Term]] = Dictionary(grouping: chain(names, aliases), by: \.0).mapValues { $0.map(\.1) }
            let alternateCodes: [FourCharCode: [Term]] = Dictionary(grouping: codes, by: \.0).mapValues { $0.map(\.1) }
            byName = Dictionary(grouping: terms, by: \.name).merging(alternateNames) { primary, _ in primary }
            byCode = Dictionary(grouping: terms, by: \.code).merging(alternateCodes) { primary, _ in primary }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.terms == rhs.terms }
        public func hash(into hasher: inout Hasher) { hasher.combine(terms) }

        public var visibleNames: [String] { OrderedSet(terms.lazy.filter { !$0.isHidden }.map(\.name)).elements }

        public func matches(_ text: String) -> [Term]? { byName[text] ?? FourCharCode(codeString: text).flatMap { code in byCode[code] } }

        fileprivate func classCode(for names: Set<TypeName>) -> FourCharCode? {
            var matches = names.lazy.flatMap { type in matches(type.rawValue) ?? [] }.makeIterator()
            return matches.next().flatMap { first in IteratorSequence(matches).allSatisfy { $0.code == first.code } ? first.code : nil }
        }
    }

    static let undeclared = Self(suites: [])

    public let commands: [Command]
    public let events: [Command]
    public internal(set) var isDynamic = false
    public let types: Scope
    public let properties: Scope
    public let enumerators: Scope
    private let handlers: [Command.Query: [(command: Int, synonym: Int?)]]
    private let scripts: [[Command]]
    private let scopes: [FourCharCode: (members: Scope, elements: Scope, implied: FourCharCode?)]
    private let enumerationScopes: [String: Scope]
    public let suites: [Term]
    public let classes: [Term]
    public let recordTypes: [Term]
    public let valueTypes: [Term]
    public let enumerations: [Term]

    public init(definition data: Data) throws(ApplicationError) { try self.init(ApplicationError.catching { try XMLDocument(data: data, options: .documentXInclude) }) }
    public init(contentsOf file: URL) throws(ApplicationError) { try self.init(ApplicationError.catching { try XMLDocument(contentsOf: file, options: .documentXInclude) }) }

    private init(_ document: XMLDocument) throws(ApplicationError) {
        let root = try ApplicationError.require(document.rootElement(), or: .invalidDefinition)
        try ApplicationError.require(root.dictionaryKind == .dictionary, .invalidDefinition)
        let levels = sequence(first: [root]) { level in level.flatMap { $0.elements(.dictionary) } }
        self.init(suites: levels.prefix { !$0.isEmpty }.joined().flatMap { $0.elements(.suite) })
    }

    private init(suites: [XMLElement]) {
        let children = suites.lazy.flatMap { $0.children ?? [] }.compactMap { $0 as? XMLElement }
        let kinds = Dictionary(grouping: children, by: \.dictionaryKind)
        let enumerated = kinds[.enumeration, default: []].map { node -> (name: String?, term: Term?, members: Scope) in
            let members = Scope(node.elements(.enumerator).lazy.compactMap { $0.term() })
            return (node[.name], node.term { _ in members.terms }, members)
        }
        self.enumerations = OrderedSet(enumerated.compactMap(\.term)).elements
        func index(_ keys: (String?, Term?) -> [String]) -> [String: Scope] {
            let pairs: [(String, Scope)] = enumerated.flatMap { row in keys(row.name, row.term).map { ($0, row.members) } }
            return Dictionary(pairs) { earlier, later in Scope(chain(earlier.terms, later.terms)) }
        }
        let names = index { name, _ in [name].compactMap(\.self) }
        let aliases = index { _, term in Array(chain(term?.synonyms ?? [], [term?.id].compacted())) }
        let codes = index { _, term in [term?.code.codeString].compactMap(\.self) }
        let alternativeCodes = index { _, term in term?.codes.map(\.codeString) ?? [] }
        let enumerationScopes = [aliases, codes, alternativeCodes].reduce(names) { scopes, additions in scopes.merging(additions) { first, _ in first } }
        let typed = { (element: XMLElement) in element.term { Self.enumerators(of: $0, in: enumerationScopes).terms } }
        let members = { (element: XMLElement) in chain(element.elements(.property), element.elements(.contents)).compactMap(typed) }
        let composite = { (element: XMLElement) in element.term { _ in members(element) } }
        let extensions = kinds[.classExtension, default: []].compactMap { element in element[.extends].map { (target: $0, node: element, members: members(element)) } }
        let extended = Dictionary(grouping: extensions, by: \.target)
        let declared = kinds[.class, default: []].compactMap { element -> Term? in
            let additions = element[.name].flatMap { extended[$0] } ?? []
            return element.term(extending: additions.map(\.node)) { _ in members(element) + additions.flatMap(\.members) }
        }
        lazy var hierarchy = Scope(declared)
        self.suites = OrderedSet(suites.compactMap { $0.term() }).elements
        classes = OrderedSet(declared.map { $0.inherits == nil ? $0 : $0.inheriting(in: hierarchy) }).elements
        recordTypes = OrderedSet(kinds[.recordType, default: []].compactMap(composite)).elements
        valueTypes = OrderedSet(kinds[.valueType, default: []].compactMap(composite)).elements
        let types = Scope(chain(classes, chain(recordTypes, valueTypes)))
        let properties = chain(recordTypes, valueTypes).lazy.flatMap(\.members)
        let classMembers = chain(extensions.lazy.flatMap(\.members), declared.lazy.flatMap(\.members))
        let verb = { (element: XMLElement) -> Command? in
            switch (element[.name], element.code(as: UInt64.self)) {
            case (let name?, let code?):
                let parameters = chain(element.elements(.parameter), element.elements(.directParameter)).compactMap(typed)
                return Command(
                    name: name, eventClass: code.eventClass, eventID: code.eventID, arguments: Scope(parameters), result: element.elements(.result).first.flatMap(typed),
                    alternatives: element.synonyms(as: UInt64.self), id: element[.id], isHidden: element[flag: .hidden], isEvent: element.dictionaryKind == .event)
            case (nil, _), (_, nil): return nil
            }
        }
        let commands = OrderedSet(kinds[.command, default: []].compactMap(verb)).elements
        self.commands = commands
        events = OrderedSet(kinds[.event, default: []].compactMap(verb)).elements
        let keys = commands.indices.lazy.flatMap { index in commands[index].queries.lazy.map { query, synonym in (query, (command: index, synonym: synonym)) } }
        handlers = Dictionary(grouping: keys, by: \.0).mapValues { $0.map(\.1) }
        let text: Set<TypeName> = [.primitive(.text), .primitive(.any)]
        let scripting = commands.lazy.filter { $0.parameters.contains { $0.isDirect && !$0.scalarTypes.isDisjoint(with: text) } }
        let (single, lists) = scripting.partitioned { $0.parameters.contains { !$0.isDirect && !$0.listTypes.isDisjoint(with: text) } }
        let standard = { (command: Command) in command.eventID == AEEventID(kAEDoScript) }
        let (other, preferred) = lists.partitioned(by: standard)
        scripts = [preferred, other, single.filter(standard)]
        self.types = types
        scopes = types.byCode.mapValues { terms in
            let members = Scope(terms.lazy.flatMap(\.members))
            let elements = Scope(terms.lazy.flatMap(\.elements).flatMap { types.matches($0) ?? [] })
            let contents = Set(members.terms.lazy.filter(\.isContents).flatMap(\.types))
            return (members: members, elements: elements, implied: types.classCode(for: contents))
        }
        self.properties = Scope(chain(properties, classMembers))
        self.enumerators = Scope(enumerated.lazy.flatMap(\.members.terms))
        self.enumerationScopes = enumerationScopes
    }

    public var scriptCandidates: [Command] { scripts.flatMap(\.self) }

    // --- [DEFINITIONS]

    static func definition(of application: RunningApplication, by deadline: ContinuousClock.Instant?, prompting: Bool = false) async throws(ApplicationError) -> Data {
        let (eventClass, eventID) = (AEEventClass(kASAppleScriptSuite), AEEventID(0x6773_6466))
        let access: Permission.Status = try await prompting ? application.automationStatus(eventClass: eventClass, eventID: eventID, prompting: true, by: deadline) : .granted
        try access.requireAutomation()
        return try await NSAppleEventDescriptor.send(
            making: { pid in .event(class: eventClass, id: eventID, target: NSAppleEventDescriptor(processIdentifier: pid)) }, to: application, by: deadline,
            reading: { reply throws(ApplicationError) in
                let text = try ApplicationError.require(reply.coerce(toDescriptorType: DescType(typeUTF8Text)), or: .invalidDefinition).data
                try ApplicationError.require(!text.isEmpty, .invalidDefinition)
                return text
            })
    }

    static func definition(terminology bundle: URL, by deadline: ContinuousClock.Instant?) async throws(ApplicationError) -> Data? {
        try await blocking(by: deadline) { () throws(ApplicationError) in
            var copied: Unmanaged<CFData>?
            let status = unsafe OSACopyScriptingDefinitionFromURL(bundle as CFURL, Int32(kOSAModeNull), &copied)
            let definition = unsafe copied?.takeRetainedValue() as Data?
            try ApplicationError.require(status == noErr || status == OSStatus(resNotFound), .osa(AppleEventStatus(status)))
            return definition
        }
    }

    // --- [TERMS]

    public static func resolve(_ name: String, in scopes: [Scope]) -> Result<Term, ApplicationError> {
        let named = scopes.firstNonNil { scope in scope.byName[name] }
        let code = named == nil ? FourCharCode(codeString: name) : nil
        let terms = named ?? code.flatMap { code in scopes.firstNonNil { scope in scope.byCode[code] } } ?? []
        return Term.resolve(name, among: terms, subject: "term", fallback: code, candidates: OrderedSet(scopes.flatMap(\.visibleNames)).elements)
    }

    public static func name(of code: FourCharCode, in scopes: [Scope]) -> String {
        let terms = scopes.firstNonNil { $0.byCode[code] } ?? []
        let named = terms.first { term in scopes.firstNonNil { $0.byName[term.name] }?.allSatisfy { $0.code == term.code } == true }
        return named.flatMap { first in terms.allSatisfy { $0.code == first.code } ? first.name : nil } ?? code.codeString
    }

    public func enumerators(of types: Set<TypeName>) -> Scope { Self.enumerators(of: types, in: enumerationScopes) }
    public func scope(_ code: FourCharCode?) -> [Scope] { containers(code, selecting: \.members) + [properties] }
    public func classes(in code: FourCharCode?) -> [Scope] { containers(code, selecting: \.elements) + [types, properties] }

    private func containers(_ code: FourCharCode?, selecting select: @escaping ((members: Scope, elements: Scope, implied: FourCharCode?)) -> Scope) -> [Scope] {
        let path = sequence(state: (next: code, seen: Set<FourCharCode>())) { state -> Scope? in
            let level = state.next.flatMap { state.seen.insert($0).inserted ? scopes[$0] : nil }
            state.next = level?.implied
            return level.map(select)
        }
        return Array(path)
    }

    public func classCode(of value: AppleEventValue) -> FourCharCode? {
        switch value {
        case .text(let name), .type(let name): return Self.resolve(name, in: [types]).success?.code
        case .specifier(let name, .property, let key, let container):
            let members = scope(classCode(of: container))
            let property = (key.text ?? key.type).map { Self.resolve($0, in: members) }
            return switch property {
            case .success(let term)? where !term.types.isEmpty: types.classCode(for: term.types)
            case .failure(.unmatched(let miss))? where miss.reason == .ambiguous: nil
            default: types.classCode(for: [TypeName(name)])
            }
        case .specifier(let name, _, _, let container): return Self.resolve(name, in: classes(in: classCode(of: container))).success?.code
        case .null: return FourCharCode(cApplication)
        case .bool, .number, .list, .record, .enumerator, .date, .file, .opaque: return nil
        }
    }

    private static func enumerators(of types: Set<TypeName>, in enumerations: [String: Scope]) -> Scope {
        let declared: [Scope] = types.sorted().compactMap { type in
            let name = type.rawValue
            return enumerations[name] ?? FourCharCode(codeString: name).flatMap { enumerations[$0.codeString] }
        }
        return switch declared.count {
        case 0: .empty
        case 1: declared[0]
        default: Scope(declared.lazy.flatMap(\.terms))
        }
    }

    // --- [COMMANDS]

    public func command(_ query: Command.Query, taking arguments: Set<String> = []) throws(ApplicationError) -> Command {
        let primary = { (command: Command) in query == .name(command.name) || query == .event(class: command.eventClass, id: command.eventID) }
        let entries = handlers[query, default: []]
        let (secondary, declared) = entries.partitioned { primary(commands[$0.command]) }
        let exact = declared.map { commands[$0.command] }
        lazy var aliases = OrderedSet(secondary.lazy.map { commands[$0.command].selecting($0.synonym) }).elements
        let fallback = entries.isEmpty ? Command.required.filter(primary) : []
        let named: [[Command]] =
            switch query {
            case .script: scripts
            case .name: [Command.language.filter(primary), exact, aliases, fallback]
            case .event: [Command.language.filter(primary), exact.isEmpty ? aliases : exact, fallback]
            }
        let names = arguments.sorted()
        let matches: [Result<Command, ApplicationError>] =
            named.firstNonNil { group in
                let accepted = group.compactMap { $0.taking(names) }
                return accepted.isEmpty ? nil : accepted
            } ?? []
        let found = matches.compactMap(\.success)
        let (kind, text): (String, String?) = query == .script ? (query.description, nil) : (Field.command.rawValue, query.description)
        let subject = names.isEmpty ? kind : "\(kind) (\(names.joined(separator: ", ")))"
        func candidates() -> [String] {
            let all = chain(Command.language, chain(commands, Command.required))
            let verbs = all.lazy.filter { !$0.isHidden && $0.taking(names)?.success != nil }
            let parameters = named.joined().lazy.flatMap(\.parameters).filter { !$0.isHidden }
            return named.joined().isEmpty ? OrderedSet(verbs.map(\.name)).elements : OrderedSet(parameters.map(\.name)).elements
        }
        return switch matches.first {
        case .failure(let failure)? where found.isEmpty: throw failure
        case nil, .some: try SearchError.single(found, subject: subject, query: text, candidates: candidates(), named: \.code.codeString).mapError(ApplicationError.unmatched).get()
        }
    }

    package func event(
        _ resolved: Command, _ arguments: [String: AppleEventValue], to pid: pid_t, activation: Activation = .preserveForeground
    ) throws(ApplicationError) -> sending NSAppleEventDescriptor {
        try ApplicationError.require(!resolved.isEvent, .undeclared)
        let encoded = try arguments.sorted { left, right in left.key < right.key }.mapCollectingErrors { key, value throws(ApplicationError) in
            let term = try resolved.parameter(key)
            return (keyword: term.primaryCode, code: term.code, value: try value.descriptor(as: term.types(for: value), in: self))
        }
        let supplied = Set(encoded.lazy.map(\.keyword))
        try ApplicationError.require(supplied.count == encoded.count && resolved.accepts(supplied), .encodingFailed)
        let parameters = encoded.map { ($0.code, $0.value) }
        let event = try NSAppleEventDescriptor.event(
            class: resolved.eventClass, id: resolved.eventID, target: NSAppleEventDescriptor(processIdentifier: pid), parameters: parameters.requiringUniqueKeywords(),
            attributes: [(AEKeyword(keySubjectAttr), .null())])
        lazy var direct = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
        lazy var property = direct?.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue == FourCharCode(formPropertyID) ? direct?.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue : nil
        lazy var statesFront = event.paramDescriptor(forKeyword: AEKeyword(keyAEData))?.forKeyword(FourCharCode(pIsFrontProcess)) != nil
        let activates =
            switch (resolved.eventClass, resolved.eventID) {
            case (AEEventClass(kAEMiscStandards), AEEventID(kAEActivate)): true
            case (AEEventClass(kAECoreSuite), AEEventID(kAESetData)): property == FourCharCode(pIsFrontProcess) || property == FourCharCode(pProperties) && statesFront
            default: false
            }
        try ApplicationError.require(activation == .allow || !activates, .activating)
        return event
    }

    // --- [ENCODING]

    public func encode(to encoder: any Encoder) throws(any Error) {
        var derived = encoder.container(keyedBy: Field.self)
        try derived.encode(commands.filter { !$0.isHidden }, forKey: .command)
        try derived.encode(suites.filter { !$0.isHidden }, forKey: .suite)
        try derived.encode(classes.filter { !$0.isHidden }, forKey: .class)
        try derived.encode(recordTypes.filter { !$0.isHidden }, forKey: .recordType)
        try derived.encode(valueTypes.filter { !$0.isHidden }, forKey: .valueType)
        try derived.encode(enumerations.filter { !$0.isHidden }, forKey: .enumeration)
        try derived.encodeIfPresent(Result { () throws(ApplicationError) in try command(.script) }.success, forKey: .script)
        try derived.encode(scriptCandidates, forKey: .scriptCandidates)
        try derived.encodeIfPresent(commands.first { command in command.eventClass == AEEventClass(kCoreEventClass) && command.eventID == AEEventID(kAEOpenDocuments) }, forKey: .open)
    }
}

private enum Field: String, CodingKey, Sendable {
    case dictionary
    case suite
    case event
    case `class`
    case enumeration
    case enumerator
    case property
    case contents
    case element
    case parameter
    case synonym
    case classExtension = "class-extension"
    case recordType = "record-type"
    case valueType = "value-type"
    case directParameter = "direct-parameter"
    case response = "responds-to"
    case direct
    case name
    case id
    case code
    case type
    case list
    case optional
    case hidden
    case plural
    case inherits
    case extends
    case command
    case parameters
    case types
    case enumerators
    case result
    case respondsTo
    case script
    case scriptCandidates
    case open
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension XMLElement {
    fileprivate var dictionaryKind: Field? { name.flatMap(Field.init(rawValue:)) }

    fileprivate subscript(_ name: Field) -> String? { attribute(forName: name.rawValue)?.stringValue }
    fileprivate subscript(flag name: Field) -> Bool { self[name].map { value in (value as NSString).boolValue } ?? false }

    fileprivate func elements(_ kind: Field) -> [XMLElement] { elements(forName: kind.rawValue) }
    fileprivate func code<Code: FixedWidthInteger & UnsignedInteger & ConvertibleFromBytes>(as _: Code.Type = FourCharCode.self) -> Code? { self[.code].flatMap(Code.init(codeString:)) }

    fileprivate func synonyms<Code: FixedWidthInteger & UnsignedInteger & ConvertibleFromBytes & Sendable>(as type: Code.Type, pluralizing: Bool = false) -> [ScriptingDictionary.Synonym<Code>] {
        elements(.synonym).compactMap { node in
            let (name, code) = (node[.name], node.code(as: type))
            let plural = node[.plural] ?? (pluralizing ? name.map { $0 + "s" } : nil)
            return name == nil && code == nil ? nil : ScriptingDictionary.Synonym(name: name, code: code, plural: plural, isHidden: name == nil || node[flag: .hidden])
        }
    }

    fileprivate func term(extending extensions: [XMLElement] = [], members: (Set<ScriptingDictionary.TypeName>) -> [ScriptingDictionary.Term] = { _ in [] }) -> ScriptingDictionary.Term? {
        let kind = dictionaryKind ?? .type
        let identity: (name: String, code: FourCharCode)? =
            switch (kind, self[.name], code()) {
            case (.contents, let name, let code): (name ?? Field.contents.rawValue, code ?? FourCharCode(pContents))
            case (.directParameter, _, _), (.result, _, _): (Field.direct.rawValue, AEKeyword(keyDirectObject))
            case (_, let name?, let code?): (name, code)
            case (_, nil, _), (_, _, nil): nil
            }
        return identity.map { identity in
            let takesPlural = [.class, .recordType, .valueType].contains(kind)
            let nodes = chain(CollectionOfOne(self), extensions)
            let alternatives = nodes.flatMap { $0.synonyms(as: FourCharCode.self, pluralizing: takesPlural) }
            let plural = self[.plural] ?? (takesPlural ? identity.name + "s" : nil)
            let choices = chain(CollectionOfOne(self), elements(.type)).compactMap { node in node[.type].map { (name: ScriptingDictionary.TypeName($0), list: node[flag: .list]) } }
            let (single, many) = choices.partitioned { $0.list }
            let scalar = Set(single.lazy.map(\.name))
            let list = Set(many.lazy.map(\.name))
            let responses: [String] = nodes.lazy.flatMap { $0.elements(.response) }.filter { !$0[flag: .hidden] }.compactMap { $0[.command] ?? $0[.name] }
            return ScriptingDictionary.Term(
                name: identity.name, code: identity.code, scalarTypes: scalar, listTypes: list, isOptional: self[flag: .optional], members: members(scalar.union(list)), alternatives: alternatives,
                plural: plural, id: self[.id], inherits: self[.inherits], isHidden: self[flag: .hidden], elements: nodes.lazy.flatMap { $0.elements(.element) }.compactMap { $0[.type] },
                respondsTo: responses, kind: kind)
        }
    }
}
