internal import Algorithms
internal import Carbon.OpenScripting
internal import CasePathsCore
public import CoreServices.AE
internal import Encoding
public import Errors
public import Foundation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

private enum Attribute: String { case name, code, type, list, hidden, plural, inherits, extends, command }

// --- [MODELS] --------------------------------------------------------------------------

public struct ScriptingDictionary: Encodable, Sendable {
    enum Kind: String, CodingKey {
        case suite, command, `class`, enumeration, enumerator, property, contents, element, parameter, result, synonym, type
        case classExtension = "class-extension", recordType = "record-type", valueType = "value-type", directParameter = "direct-parameter", respondsTo = "responds-to"

        var pluralSuffix: String? {
            switch self {
            case .class, .recordType, .valueType: "s"
            case .suite, .command, .enumeration, .enumerator, .property, .contents, .element, .parameter, .result, .synonym, .type, .classExtension, .directParameter, .respondsTo: nil
            }
        }
    }

    enum Primitive: String, Sendable {
        case any, alias, date, file, integer, specifier, text, type
        case fileSpecification = "file specification"
    }

    enum TypeName: Hashable, Comparable, ExpressibleByStringLiteral, Sendable {
        case primitive(Primitive)
        case named(String)

        init(_ rawValue: String) { self = Primitive(rawValue: rawValue).map(Self.primitive) ?? .named(rawValue) }

        init(stringLiteral value: String) { self.init(value) }

        var rawValue: String {
            switch self {
            case .primitive(let primitive): primitive.rawValue
            case .named(let name): name
            }
        }

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct Term: Encodable, Hashable, Sendable {
        public let name: String
        public let code: FourCharCode
        var types: Set<TypeName> = []
        var list = false
        var members: [Self] = []
        var synonyms: [String] = []
        var codes: [FourCharCode] = []
        var hidden = false
        var elements: [String] = []
        var respondsTo: [String] = []

        static func direct(_ type: (types: Set<TypeName>, list: Bool)) -> Self { Self(name: "direct", code: AEKeyword(keyDirectObject), types: type.types, list: type.list) }

        var isDirect: Bool { code == AEKeyword(keyDirectObject) }
        var acceptsText: Bool { types.contains(.primitive(.text)) || types.contains(.primitive(.any)) }

        private enum Key: CodingKey { case name, code, respondsTo }

        public func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: Key.self)
            try fields.encode(name, forKey: .name)
            try fields.encode(code.codeString, forKey: .code)
            try fields.encodeIfPresent(respondsTo.isEmpty ? nil : respondsTo, forKey: .respondsTo)
        }
    }

    public struct Command: Encodable, Hashable, Sendable {
        public enum Query: Sendable {
            case name(String)
            case code(UInt64)
            case script
        }

        static let language: [Self] = [
            Self(name: "get", eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData), parameters: [.direct(([.primitive(.specifier)], false))]),
            Self(
                name: "set", eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAESetData),
                parameters: [.direct(([.primitive(.specifier)], false)), Term(name: "to", code: AEKeyword(keyAEData), types: [.primitive(.any)])])
        ]

        public let name: String
        public let eventClass: AEEventClass
        public let eventID: AEEventID
        public let parameters: [Term]
        var resultTypes: Set<TypeName> = []
        var resultList = false
        var synonyms: [String] = []
        var hidden = false

        public var code: UInt64 { UInt64(eventClass) << 32 | UInt64(eventID) }

        private enum Key: CodingKey { case name, code, parameters, types, list, enumerators, result }

        public func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: Key.self)
            try fields.encode(name, forKey: .name)
            try fields.encode(code.codeString, forKey: .code)
            var listed = fields.nestedUnkeyedContainer(forKey: .parameters)
            try parameters.forEach { parameter in
                var row = listed.nestedContainer(keyedBy: Key.self)
                try row.encode(parameter.name, forKey: .name)
                try row.encode(parameter.code.codeString, forKey: .code)
                try row.encode(parameter.types.sorted().map(\.rawValue), forKey: .types)
                try row.encode(parameter.list, forKey: .list)
                try row.encode(parameter.members, forKey: .enumerators)
            }
            _ = try (resultTypes.isEmpty ? nil : resultTypes).map { types in
                var result = fields.nestedContainer(keyedBy: Key.self, forKey: .result)
                try result.encode(types.sorted().map(\.rawValue), forKey: .types)
                try result.encode(resultList, forKey: .list)
            }
        }
    }

    struct Scope: Sendable {
        let terms: [Term]
        let byName: [String: [Term]]
        let byCode: [FourCharCode: [Term]]
        let visibleNames: [String]

        init(_ terms: [Term]) {
            func index<Key: Hashable>(_ primary: (Term) -> Key, _ aliases: (Term) -> [Key]) -> [Key: [Term]] {
                let aliased: [(Key, [Term])] = terms.flatMap { (term: Term) -> [(Key, [Term])] in aliases(term).map { key in (key, [term]) } }
                return Dictionary(grouping: terms, by: primary).merging(Dictionary(aliased, uniquingKeysWith: +)) { kept, _ in kept }
            }
            self.terms = terms
            byName = index(\.name, \.synonyms)
            byCode = index(\.code, \.codes)
            visibleNames = OrderedSet(terms.filter { term in !term.hidden }.map(\.name)).elements
        }

        func contains(_ text: String) -> Bool { byName[text] != nil || FourCharCode(codeString: text).flatMap { code in byCode[code] } != nil }
    }

    private enum Key: CodingKey { case script, open }

    public let commands: [Command]
    let script: Command?
    let declarations: OrderedDictionary<Kind, [Term]>
    let types: Scope
    let scopes: [FourCharCode: (members: Scope, elements: Scope)]
    let properties: Scope
    let enumerators: Scope
    let enumerated: [String: Scope]

    public init(definition data: Data) throws(DomainError<AppleEventReason>) {
        let document = try DomainError<AppleEventReason>.catching(subject: "scripting definition XML") { try XMLDocument(data: data, options: .documentXInclude) }
        let suites: [XMLElement] = document.rootElement()?.elements(.suite) ?? []
        let kinds: [Kind?: [XMLElement]] = Dictionary(grouping: suites + suites.flatMap { suite in suite.children?.compactMap { node in node as? XMLElement } ?? [] }, by: \.dictionaryKind)
        let enumerations: [Term] = kinds[.enumeration, default: []].compactMap { enumeration in enumeration.term(members: enumeration.elements(.enumerator).compactMap { item in item.term() }) }
        let enumerated: [String: [Term]] = Dictionary(enumerations.map { enumeration in (enumeration.name, enumeration.members) }) { existing, extra in OrderedSet(existing + extra).elements }
        let typed = { (element: XMLElement) -> Term? in element.term(members: OrderedSet(element.declared.types.sorted().flatMap { type in enumerated[type.rawValue] ?? [] }).elements) }
        let properties = { (element: XMLElement) -> [Term] in (element.elements(.property) + element.elements(.contents)).compactMap(typed) }
        let composite = { (element: XMLElement) -> Term? in element.term(members: properties(element)) }
        let extended: [Term] = kinds[.classExtension, default: []].compactMap { element in
            element[.extends].map { target in Term(name: target, code: 0, members: properties(element), elements: element.elementTypes, respondsTo: element.respondsTo) }
        }
        let extensions = OrderedDictionary(grouping: extended, by: \.name)
        let declared: [(term: Term, inherits: String?)] = kinds[.class, default: []].compactMap { element in composite(element).map { term in (term, element[.inherits]) } }
        let named = declared.keyed(by: \.term.name) { _, earlier, _ in earlier }
        let classes: [Term] = declared.map { root in
            let lineage: [Term] = sequence(first: (node: root, seen: Set([root.term.name]))) { step in
                step.node.inherits.flatMap { parent in named[parent] }.flatMap { next in step.seen.contains(next.term.name) ? nil : (node: next, seen: step.seen.union([next.term.name])) }
            }.flatMap { step in [step.node.term] + extensions[step.node.term.name, default: []] }
            let (members, respondsTo) = (OrderedSet(lineage.flatMap(\.members)).elements, OrderedSet(lineage.flatMap(\.respondsTo)).elements)
            return Term(
                name: root.term.name, code: root.term.code, members: members, synonyms: root.term.synonyms, codes: root.term.codes, hidden: root.term.hidden, elements: lineage.flatMap(\.elements),
                respondsTo: respondsTo)
        }
        let (recordTypes, valueTypes) = (kinds[.recordType, default: []].compactMap(composite), kinds[.valueType, default: []].compactMap(composite))
        let listed: OrderedDictionary<Kind, [Term]> = [
            .suite: kinds[.suite, default: []].compactMap { suite in suite.term() }, .class: classes, .recordType: recordTypes, .valueType: valueTypes, .enumeration: enumerations
        ]
        let parsed: [Command] = kinds[.command, default: []].compactMap { element in
            let result = element.elements(.result).first?.declared
            let parameters: [Term] = OrderedSet(element.elements(.parameter).compactMap(typed)).elements + element.elements(.directParameter).map { parameter in Term.direct(parameter.declared) }
            return switch (element[.name], element.code(as: UInt64.self)) {
            case let (name?, code?):
                Command(
                    name: name, eventClass: AEEventClass(truncatingIfNeeded: code >> 32), eventID: AEEventID(truncatingIfNeeded: code), parameters: parameters, resultTypes: result?.types ?? [],
                    resultList: result?.list ?? false, synonyms: element.elements(.synonym).compactMap { synonym in synonym[.name] }, hidden: element[flag: .hidden])
            case (nil, _), (_, nil): nil
            }
        }
        let declarations = listed.mapValues { terms in OrderedSet(terms).elements }
        let typeTerms: [Term] = [Kind.class, .recordType, .valueType].flatMap { kind in declarations[kind, default: []] }
        let types = Scope(typeTerms)
        let unique = OrderedSet(parsed).elements
        let scripting = unique.filter { command in command.parameters.contains { term in term.isDirect && term.acceptsText } }
        let declaredProperties: [Term] = (recordTypes + valueTypes).flatMap(\.members) + extended.flatMap(\.members) + declared.flatMap(\.term.members)
        commands = unique
        script =
            scripting.first { command in command.parameters.contains { term in !term.isDirect && term.list && term.acceptsText } }
            ?? scripting.first { command in command.eventID == AEEventID(kAEDoScript) }
        self.declarations = declarations
        self.types = types
        scopes = Dictionary(grouping: typeTerms, by: \.code).mapValues { terms in
            (members: Scope(terms.flatMap(\.members)), elements: Scope(terms.flatMap(\.elements).flatMap { name in types.byName[name] ?? [] }))
        }
        self.properties = Scope(OrderedSet(declaredProperties).elements)
        enumerators = Scope(declarations[.enumeration, default: []].flatMap(\.members))
        self.enumerated = enumerated.mapValues(Scope.init)
    }

    public func encode(to encoder: any Encoder) throws {
        var listing = encoder.container(keyedBy: Kind.self)
        try listing.encode(commands.filter { command in !command.hidden }, forKey: .command)
        try declarations.forEach { kind, terms in try listing.encode(terms.filter { term in !term.hidden }, forKey: kind) }
        var derived = encoder.container(keyedBy: Key.self)
        try derived.encodeIfPresent(script, forKey: .script)
        try derived.encodeIfPresent(commands.first { command in command.eventClass == AEEventClass(kCoreEventClass) && command.eventID == AEEventID(kAEOpenDocuments) }, forKey: .open)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ScriptingDictionary {
    // --- [TERMS]

    static func resolve(_ name: String, in scopes: [Scope]) -> Result<Term, AggregateError<DomainError<AppleEventReason>>> {
        let named = scopes.firstNonNil { scope in scope.byName[name] } ?? []
        return AggregateError.lift(
            SearchError.single(
                named.isEmpty ? [FourCharCode(codeString: name)].compactMap(\.self) : OrderedSet(named.map(\.code)).elements, subject: "term", query: name,
                candidates: OrderedSet(scopes.flatMap(\.visibleNames)).elements, named: \.codeString
            ).map { code in Term(name: name, code: code, types: Set(named.flatMap(\.types)), list: named.contains(where: \.list)) }
        ) { miss in DomainError<AppleEventReason>(subject: name, reason: .unmatched(miss)) }
    }

    static func name(of code: FourCharCode, in scopes: [Scope]) -> String {
        let unambiguous = { (term: Term) in scopes.firstNonNil { scope in scope.byName[term.name] }?.allSatisfy { candidate in candidate.code == term.code } == true }
        return scopes.firstNonNil { scope in scope.byCode[code] }?.first(where: unambiguous)?.name ?? code.codeString
    }

    func scope(_ code: FourCharCode?) -> [Scope] { [code.flatMap { code in scopes[code]?.members }, properties].compactMap(\.self) }

    func classes(in code: FourCharCode?) -> [Scope] { [code.flatMap { code in scopes[code]?.elements }, types, properties].compactMap(\.self) }

    func classCode(of value: AppleEventValue) -> FourCharCode? {
        switch value {
        case .text(let name), .type(let name), .specifier(class: let name, form: _, key: _, container: _): Self.resolve(name, in: [types])[case: \.success]?.code
        case .null: FourCharCode(cApplication)
        case .bool, .number, .list, .record, .enumerator, .date, .file, .opaque: nil
        }
    }

    func enumerators(of types: Set<TypeName>) -> Scope {
        let found = types.sorted().compactMap { type in enumerated[type.rawValue] }
        return found.count == 1 ? found[0] : Scope(found.flatMap(\.terms))
    }

    // --- [COMMANDS]

    func command(_ query: Command.Query, taking arguments: Set<String>) -> Result<Command, AggregateError<DomainError<AppleEventReason>>> {
        let (matches, kind, text): ((Command) -> Bool, String, String?) =
            switch query {
            case .name(let name): ({ command in command.name == name || command.synonyms.contains(name) }, "command", name)
            case .code(let code): ({ command in command.code == code }, "command", code.codeString)
            case .script: ({ command in command == script }, "script command", nil)
            }
        let codes = arguments.map { argument in (argument, FourCharCode(codeString: argument)) }
        let takes = { (command: Command) in
            codes.allSatisfy { argument, code in command.parameters.contains { term in term.name == argument || term.synonyms.contains(argument) || term.code == code } }
        }
        let named = [Command.language, commands].map { scope in scope.filter(matches) }
        let candidates = {
            named.joined().isEmpty
                ? OrderedSet((Command.language + commands).filter { command in takes(command) && !command.hidden }.map(\.name)).elements : Scope(named.joined().flatMap(\.parameters)).visibleNames
        }
        return AggregateError.lift(
            SearchError.single(
                named.lazy.map { scope in scope.filter(takes) }.first { found in !found.isEmpty } ?? [], subject: arguments.isEmpty ? kind : "\(kind) (\(arguments.sorted().joined(separator: ", ")))",
                query: text, candidates: candidates(), named: \.code.codeString)
        ) { miss in DomainError<AppleEventReason>(subject: text ?? miss.subject, reason: .unmatched(miss)) }
    }

    // --- [EVENTS]

    public func send(
        _ query: Command.Query, arguments: [String: AppleEventValue], target: sending NSAppleEventDescriptor, within deadline: Duration? = nil
    ) async throws(AggregateError<DomainError<AppleEventReason>>) -> AppleEventValue {
        let resolved = try command(query, taking: Set(arguments.keys)).get()
        let scopes = [Scope(resolved.parameters)]
        let parameters: [(AEKeyword, NSAppleEventDescriptor)] = try AggregateError.traverse(arguments.sorted { left, right in left.key < right.key }) { key, value in
            Result { () throws(AggregateError<DomainError<AppleEventReason>>) in
                let term = try Self.resolve(key, in: scopes).get()
                return (term.code, try value.descriptor(as: term.types, in: self))
            }
        }.get()
        let event = NSAppleEventDescriptor.event(class: resolved.eventClass, id: resolved.eventID, target: target, parameters: parameters, attributes: [(AEKeyword(keySubjectAttr), .null())])
        let direct = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
        let permitted =
            switch (resolved.eventClass, resolved.eventID, direct?.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue, direct?.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue) {
            case (AEEventClass(kAEMiscStandards), AEEventID(kAEActivate), _, _), (AEEventClass(kAECoreSuite), AEEventID(kAESetData), FourCharCode(formPropertyID), FourCharCode(pIsFrontProcess)),
                (AEEventClass(kAECoreSuite), AEEventID(kAESetData), FourCharCode(formPropertyID), FourCharCode(pProperties))
            where event.paramDescriptor(forKeyword: AEKeyword(keyAEData))?.forKeyword(FourCharCode(pIsFrontProcess)) != nil:
                throw AggregateError(first: DomainError<AppleEventReason>(subject: "\(resolved.name) (\(resolved.code.codeString))", reason: .activating))
            default: event
            }
        do throws(DomainError<AppleEventReason>) {
            return try await NSAppleEventDescriptor.send(
                permitted, within: deadline,
                formatOffending: { object in
                    switch Result(catching: { try JSONLines.encoder().encode(AppleEventValue(object, in: self)) }) {
                    case .success(let data): String(decoding: data, as: UTF8.self)
                    case .failure(let error): error.localizedDescription
                    }
                }, reading: { reply in AppleEventValue(reply, in: self) })
        } catch { throw AggregateError(first: error) }
    }
}

extension XMLElement {
    fileprivate var dictionaryKind: ScriptingDictionary.Kind? { name.flatMap(ScriptingDictionary.Kind.init(rawValue:)) }
    fileprivate var declared: (types: Set<ScriptingDictionary.TypeName>, list: Bool) {
        let declared = [self] + elements(.type)
        return (Set(declared.compactMap { type in type[.type].map { raw in ScriptingDictionary.TypeName(raw) } }), declared.contains { type in type[flag: .list] })
    }
    fileprivate var elementTypes: [String] { elements(.element).compactMap { element in element[.type] } }
    fileprivate var respondsTo: [String] { elements(.respondsTo).filter { command in !command[flag: .hidden] }.compactMap { command in command[.command] ?? command[.name] } }

    fileprivate subscript(_ name: Attribute) -> String? { attribute(forName: name.rawValue)?.stringValue }
    fileprivate subscript(flag name: Attribute) -> Bool { self[name] == "yes" }

    fileprivate func elements(_ kind: ScriptingDictionary.Kind) -> [XMLElement] { elements(forName: kind.rawValue) }
    fileprivate func code<Code: FixedWidthInteger & UnsignedInteger>(as _: Code.Type = FourCharCode.self) -> Code? { self[.code].flatMap(Code.init(codeString:)) }

    fileprivate func term(members: [ScriptingDictionary.Term] = []) -> ScriptingDictionary.Term? {
        let (declared, synonyms) = (declared, elements(.synonym))
        let named = synonyms.compactMap { synonym in synonym[.name].map { name in (name: name, plural: synonym[.plural]) } }
        let identity: (name: String, code: FourCharCode)? =
            switch (self[.name], code(), dictionaryKind) {
            case let (name?, code?, _): (name, code)
            case let (name, code, .contents?): (name ?? ScriptingDictionary.Kind.contents.rawValue, code ?? FourCharCode(pContents))
            case (nil, _, _), (_, nil, _): nil
            }
        return identity.map { identity in
            let plurals: [String] = ([(name: identity.name, plural: self[.plural])] + named).compactMap { entry in entry.plural ?? dictionaryKind?.pluralSuffix.map { suffix in entry.name + suffix } }
            return ScriptingDictionary.Term(
                name: identity.name, code: identity.code, types: declared.types, list: declared.list, members: members, synonyms: named.map(\.name) + plurals,
                codes: synonyms.compactMap { synonym in synonym.code() }, hidden: self[flag: .hidden], elements: elementTypes, respondsTo: respondsTo)
        }
    }
}
