internal import Carbon.OpenScripting
internal import CasePathsCore
public import CoreServices.AE
internal import Encoding
public import Errors
public import Foundation
internal import OrderedCollections

// --- [MODELS] --------------------------------------------------------------------------

public final class ScriptingDictionary: Encodable, Sendable {
    enum Kind: String, CodingKey {
        case dictionary
        case suite
        case command
        case `class`
        case classExtension = "class-extension"
        case recordType = "record-type"
        case valueType = "value-type"
        case enumeration
        case enumerator
        case property
        case contents
        case element
        case parameter
        case directParameter = "direct-parameter"
        case result
        case respondsTo = "responds-to"
        case synonym
        case type
    }

    enum Attribute: String {
        case name, code, type, list, hidden, plural, inherits, extends, command
        static let yes = "yes"
    }

    public enum Primitive: String, CaseIterable, Hashable, Sendable {
        case any, alias, date, file, integer, specifier, text, type
        case fileSpecification = "file specification"
    }

    public enum TypeName: Hashable, Comparable, ExpressibleByStringLiteral, Sendable {
        case primitive(Primitive)
        case named(String)

        public init(_ rawValue: String) {
            self = Primitive(rawValue: rawValue).map(Self.primitive) ?? .named(rawValue)
        }

        public init(stringLiteral value: String) {
            self.init(value)
        }

        public var rawValue: String {
            switch self {
                case .primitive(let primitive): primitive.rawValue
                case .named(let name): name
            }
        }

        public var primitive: Primitive? {
            switch self {
                case .primitive(let primitive): primitive
                case .named: nil
            }
        }

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public struct Term: Encodable, Hashable, Sendable {
        public let name: String
        public let code: FourCharCode
        let types: Set<TypeName>
        let list: Bool
        let members: [Self]
        let synonyms: [String]
        let codes: [FourCharCode]
        let hidden: Bool
        let elements: [String]
        public let respondsTo: [String]

        init(
            name: String,
            code: FourCharCode,
            types: Set<TypeName>,
            list: Bool,
            members: [Self],
            synonyms: [String] = [],
            codes: [FourCharCode] = [],
            hidden: Bool = false,
            elements: [String] = [],
            respondsTo: [String] = [],
        ) {
            self.name = name
            self.code = code
            self.types = types
            self.list = list
            self.members = members
            self.synonyms = synonyms
            self.codes = codes
            self.hidden = hidden
            self.elements = elements
            self.respondsTo = respondsTo
        }

        static func direct(_ type: (types: Set<TypeName>, list: Bool)) -> Self {
            Self(name: "direct", code: AEKeyword(keyDirectObject), types: type.types, list: type.list, members: [])
        }

        var isDirect: Bool { code == AEKeyword(keyDirectObject) }
        var acceptsText: Bool { types.contains(.primitive(.text)) || types.contains(.primitive(.any)) }

        private enum Key: CodingKey { case name, code, respondsTo }

        public func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: Key.self)
            try fields.encode(name, forKey: .name)
            try fields.encode(code.codeString, forKey: .code)
            if !respondsTo.isEmpty { try fields.encode(respondsTo, forKey: .respondsTo) }
        }
    }

    public struct Command: Encodable, Hashable, Sendable {
        public enum Query: CustomStringConvertible, Sendable {
            case name(String)
            case code(UInt64)

            public var description: String {
                switch self {
                    case .name(let name): name
                    case .code(let code): code.codeString
                }
            }
        }

        static let language: [Self] = [
            Self(name: "get", eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData), parameters: [.direct(([.primitive(.specifier)], false))]),
            Self(
                name: "set",
                eventClass: AEEventClass(kAECoreSuite),
                eventID: AEEventID(kAESetData),
                parameters: [.direct(([.primitive(.specifier)], false)), Term(name: "to", code: AEKeyword(keyAEData), types: [.primitive(.any)], list: false, members: [])],
            ),
        ]

        public let name: String
        public let eventClass: AEEventClass
        public let eventID: AEEventID
        public let parameters: [Term]
        public let resultTypes: Set<TypeName>
        public let resultList: Bool
        let synonyms: [String]
        let hidden: Bool

        init(
            name: String,
            eventClass: AEEventClass,
            eventID: AEEventID,
            parameters: [Term],
            resultTypes: Set<TypeName> = [],
            resultList: Bool = false,
            synonyms: [String] = [],
            hidden: Bool = false,
        ) {
            self.name = name
            self.eventClass = eventClass
            self.eventID = eventID
            self.parameters = parameters
            self.resultTypes = resultTypes
            self.resultList = resultList
            self.synonyms = synonyms
            self.hidden = hidden
        }

        private enum Key: CodingKey { case name, code, parameters, types, list, enumerators, result }

        public var code: UInt64 { UInt64(eventClass) << 32 | UInt64(eventID) }

        public func encode(to encoder: any Encoder) throws {
            var row = encoder.container(keyedBy: Key.self)
            try row.encode(name, forKey: .name)
            try row.encode(code.codeString, forKey: .code)
            var listed = row.nestedUnkeyedContainer(forKey: .parameters)
            for parameter in parameters {
                var fields = listed.nestedContainer(keyedBy: Key.self)
                try fields.encode(parameter.name, forKey: .name)
                try fields.encode(parameter.code.codeString, forKey: .code)
                try fields.encode(parameter.types.map(\.rawValue).sorted(), forKey: .types)
                try fields.encode(parameter.list, forKey: .list)
                try fields.encode(parameter.members, forKey: .enumerators)
            }
            if !resultTypes.isEmpty {
                var result = row.nestedContainer(keyedBy: Key.self, forKey: .result)
                try result.encode(resultTypes.map(\.rawValue).sorted(), forKey: .types)
                try result.encode(resultList, forKey: .list)
            }
        }
    }

    struct Scope: Sendable {
        let terms: [Term]
        let byName: OrderedDictionary<String, [Term]>
        let byCode: [FourCharCode: [Term]]
        let visibleNames: [String]

        init(_ terms: [Term]) {
            let aliased: [(String, Term)] = terms.flatMap { term in term.synonyms.map { name in (name, term) } }
            let recoded: [(FourCharCode, Term)] = terms.flatMap { term in term.codes.map { code in (code, term) } }
            let synonyms = OrderedDictionary(grouping: aliased, by: \.0).mapValues { pairs in pairs.map(\.1) }
            let codes = Dictionary(grouping: recoded, by: \.0).mapValues { pairs in pairs.map(\.1) }
            self.terms = terms
            byName = OrderedDictionary(grouping: terms, by: \.name).merging(synonyms) { primary, _ in primary }
            byCode = Dictionary(grouping: terms, by: \.code).merging(codes) { primary, _ in primary }
            visibleNames = OrderedSet(terms.filter { term in !term.hidden }.map(\.name)).elements
        }

        func contains(_ text: String) -> Bool {
            byName[text] != nil || FourCharCode(codeString: text).flatMap { code in byCode[code] } != nil
        }
    }

    struct DeclaredClass {
        let term: Term
        let inherits: String?
        let plural: String?
        let synonymPlurals: [(name: String, plural: String?)]
    }

    struct ClassExtension {
        let properties: [Term]
        let elements: [String]
        let respondsTo: [String]
    }

    struct Declarations {
        let suites: [Term]
        let commands: [Command]
        let classes: [DeclaredClass]
        let extensions: [String: ClassExtension]
        let recordTypes: [Term]
        let valueTypes: [Term]
        let enumerations: [Term]
        let enumerated: [String: [Term]]
        let allProperties: [Term]
    }

    private enum Key: CodingKey { case script, open }

    public let commands: [Command]
    let script: Command?
    let declarations: OrderedDictionary<Kind, [Term]>
    let types: Scope
    let members: [FourCharCode: Scope]
    let contained: [FourCharCode: Scope]
    let properties: Scope
    let enumerators: Scope
    let enumerations: [String: Scope]

    init(_ parsed: Declarations) {
        let commands = OrderedSet(parsed.commands).elements
        let scripting = commands.filter { command in command.parameters.contains { term in term.isDirect && term.acceptsText } }
        let classesByName = Dictionary(grouping: parsed.classes, by: \.term.name)
        func lineage(of root: DeclaredClass) -> [DeclaredClass] {
            sequence(state: (frontier: [root], seen: Set([root.term.name]))) { state -> [DeclaredClass]? in
                guard !state.frontier.isEmpty else { return nil }
                let level = state.frontier
                state.frontier =
                    level
                    .flatMap { current in current.inherits.flatMap { name in classesByName[name] } ?? [] }
                    .filter { parent in state.seen.insert(parent.term.name).inserted }
                return level
            }
            .flatMap(\.self)
        }
        let classTerms: [Term] = OrderedSet(
            parsed.classes.map { cls in
                let ancestors = lineage(of: cls)
                let props = OrderedSet(ancestors.flatMap { ancestor in ancestor.term.members + (parsed.extensions[ancestor.term.name]?.properties ?? []) }).elements
                let elems = ancestors.flatMap { ancestor in ancestor.term.elements + (parsed.extensions[ancestor.term.name]?.elements ?? []) }
                let responds = OrderedSet(ancestors.flatMap { ancestor in ancestor.term.respondsTo + (parsed.extensions[ancestor.term.name]?.respondsTo ?? []) }).elements
                let plurals: [String] = ([(name: cls.term.name, plural: cls.plural)] + cls.synonymPlurals).map { entry in entry.plural ?? entry.name + "s" }
                return Term(
                    name: cls.term.name,
                    code: cls.term.code,
                    types: [],
                    list: false,
                    members: props,
                    synonyms: cls.synonymPlurals.map(\.name) + plurals,
                    codes: cls.term.codes,
                    hidden: cls.term.hidden,
                    elements: elems,
                    respondsTo: responds,
                )
            }
        ).elements
        let declared: OrderedDictionary<Kind, [Term]> = [
            .suite: OrderedSet(parsed.suites).elements,
            .class: classTerms,
            .recordType: OrderedSet(parsed.recordTypes).elements,
            .valueType: OrderedSet(parsed.valueTypes).elements,
            .enumeration: OrderedSet(parsed.enumerations).elements,
        ]
        let declaredTypes = [Kind.class, .recordType, .valueType].flatMap { kind in declared[kind, default: []] }
        let coded = Dictionary(grouping: declaredTypes, by: \.code)
        let types = Scope(declaredTypes)
        self.commands = commands
        self.script =
            scripting.first { command in command.parameters.contains { term in !term.isDirect && term.list && term.acceptsText } }
            ?? scripting.first { command in command.eventID == AEEventID(kAEDoScript) }
        declarations = declared
        self.types = types
        members = coded.mapValues { terms in Scope(terms.flatMap(\.members)) }
        contained = coded.mapValues { terms in Scope(terms.flatMap(\.elements).flatMap { name in types.byName[name] ?? [] }) }
        self.properties = Scope(OrderedSet(parsed.allProperties).elements)
        self.enumerators = Scope(declared[.enumeration, default: []].flatMap(\.members))
        self.enumerations = parsed.enumerated.mapValues(Scope.init)
    }

    public convenience init(definition data: Data) throws(DomainError<AppleEventReason>) {
        self.init(try Self.parseSdef(data: data))
    }

    public func encode(to encoder: any Encoder) throws {
        var listing = encoder.container(keyedBy: Kind.self)
        try listing.encode(commands.filter { command in !command.hidden }, forKey: .command)
        for (kind, terms) in declarations { try listing.encode(terms.filter { term in !term.hidden }, forKey: kind) }
        var derived = encoder.container(keyedBy: Key.self)
        try derived.encodeIfPresent(script, forKey: .script)
        try derived.encodeIfPresent(commands.first { command in command.eventClass == AEEventClass(kCoreEventClass) && command.eventID == AEEventID(kAEOpenDocuments) }, forKey: .open)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ScriptingDictionary {
    // --- [TERMS]

    static func resolve(_ name: String, in scopes: [Scope]) -> Result<Term, AggregateError<DomainError<AppleEventReason>>> {
        let named = scopes.lazy.compactMap { scope in scope.byName[name] }.first ?? []
        let codes = named.isEmpty ? [FourCharCode(codeString: name)].compactMap(\.self) : OrderedSet(named.map(\.code)).elements
        return AggregateError.lift(
            SearchError.single(codes, subject: "term", query: name, candidates: OrderedSet(scopes.flatMap(\.visibleNames)).elements, named: \.codeString)
                .map { code in Term(name: name, code: code, types: Set(named.flatMap(\.types)), list: named.contains(where: \.list), members: []) }
        ) { miss in DomainError<AppleEventReason>(subject: name, reason: .unmatched(miss)) }
    }

    static func name(of code: FourCharCode, in scopes: [Scope]) -> String {
        let found: [Term] = scopes.lazy.compactMap { scope in scope.byCode[code] }.first ?? []
        return found.first { term in
            let matched = scopes.lazy.compactMap { scope in scope.byName[term.name] }.first ?? []
            return !matched.isEmpty && matched.allSatisfy { candidate in candidate.code == term.code }
        }?.name ?? code.codeString
    }

    func scope(_ code: FourCharCode?) -> [Scope] {
        [code.flatMap { code in members[code] }, properties].compactMap(\.self)
    }

    func classes(in code: FourCharCode?) -> [Scope] {
        [code.flatMap { code in contained[code] }, types, properties].compactMap(\.self)
    }

    func classCode(of value: AppleEventValue) -> FourCharCode? {
        switch value {
            case .text(let name), .type(let name), .specifier(class: let name, form: _, key: _, container: _):
                Self.resolve(name, in: [types])[case: \.success]?.code
            case .null: FourCharCode(cApplication)
            case .bool, .number, .list, .record, .enumerator, .date, .file, .opaque: nil
        }
    }

    func enumerators(of types: Set<TypeName>) -> Scope {
        let scopes = types.sorted().compactMap { type in enumerations[type.rawValue] }
        return scopes.count == 1 ? scopes[0] : Scope(scopes.flatMap(\.terms))
    }
}
