import Carbon.OpenScripting
import CasePathsCore
package import CoreServices.AE
import Encoding
package import Errors
package import Foundation
import OrderedCollections

// --- [CONSTANTS] -----------------------------------------------------------------------

private let getScriptingDefinitionEvent = AEEventID(0x6773_6466)

// --- [MODELS] --------------------------------------------------------------------------

package final class ScriptingDictionary: Encodable, Sendable {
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

    enum Primitive: String {
        case any, alias, date, file, integer, specifier, text, type
        case fileSpecification = "file specification"
    }

    package struct Term: Encodable, Hashable, Sendable {
        package let name: String
        package let code: FourCharCode
        let types: Set<String>
        let list: Bool
        let members: [Self]
        var synonyms: [String] = []
        var codes: [FourCharCode] = []
        var hidden = false
        var elements: [String] = []
        package var respondsTo: [String] = []

        static func direct(_ type: (types: Set<String>, list: Bool)) -> Self { Self(name: "direct", code: AEKeyword(keyDirectObject), types: type.types, list: type.list, members: []) }

        var isDirect: Bool { code == AEKeyword(keyDirectObject) }
        var primitives: Set<Primitive> { Set(types.compactMap(Primitive.init(rawValue:))) }
        var acceptsText: Bool { !primitives.isDisjoint(with: [.text, .any]) }

        private enum Key: CodingKey { case name, code, respondsTo }

        package func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: Key.self)
            try fields.encode(name, forKey: .name)
            try fields.encode(code.codeString, forKey: .code)
            if !respondsTo.isEmpty { try fields.encode(respondsTo, forKey: .respondsTo) }
        }
    }

    package struct Command: Encodable, Hashable, Sendable {
        package enum Query: CustomStringConvertible, Sendable {
            case name(String)
            case code(UInt64)

            package var description: String {
                switch self {
                    case .name(let name): name
                    case .code(let code): code.codeString
                }
            }
        }

        static let language: [Self] = [
            Self(name: "get", eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData), parameters: [.direct(([Primitive.specifier.rawValue], false))]),
            Self(
                name: "set",
                eventClass: AEEventClass(kAECoreSuite),
                eventID: AEEventID(kAESetData),
                parameters: [.direct(([Primitive.specifier.rawValue], false)), Term(name: "to", code: AEKeyword(keyAEData), types: [Primitive.any.rawValue], list: false, members: [])],
            ),
        ]

        package let name: String
        package let eventClass: AEEventClass
        package let eventID: AEEventID
        package let parameters: [Term]
        package var resultTypes: Set<String> = []
        package var resultList = false
        var synonyms: [String] = []
        var hidden = false

        private enum Key: CodingKey { case name, code, parameters, types, list, enumerators, result }

        package var code: UInt64 { UInt64(eventClass) << 32 | UInt64(eventID) }

        package func encode(to encoder: any Encoder) throws {
            var row = encoder.container(keyedBy: Key.self)
            try row.encode(name, forKey: .name)
            try row.encode(code.codeString, forKey: .code)
            var listed = row.nestedUnkeyedContainer(forKey: .parameters)
            for parameter in parameters {
                var fields = listed.nestedContainer(keyedBy: Key.self)
                try fields.encode(parameter.name, forKey: .name)
                try fields.encode(parameter.code.codeString, forKey: .code)
                try fields.encode(parameter.types.sorted(), forKey: .types)
                try fields.encode(parameter.list, forKey: .list)
                try fields.encode(parameter.members, forKey: .enumerators)
            }
            if !resultTypes.isEmpty {
                var result = row.nestedContainer(keyedBy: Key.self, forKey: .result)
                try result.encode(resultTypes.sorted(), forKey: .types)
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

    fileprivate struct DeclaredClass {
        let term: Term
        let inherits: String?
        let plural: String?
        let synonymPlurals: [(name: String, plural: String?)]
    }

    fileprivate struct ClassExtension {
        var properties: [Term] = []
        var elements: [String] = []
        var respondsTo: [String] = []
    }

    fileprivate struct Declarations {
        var suites: [Term] = []
        var commands: [Command] = []
        var classes: [DeclaredClass] = []
        var extensions: [String: ClassExtension] = [:]
        var recordTypes: [Term] = []
        var valueTypes: [Term] = []
        var enumerations: [Term] = []
        var enumerated: [String: [Term]] = [:]
        var allProperties: [Term] = []
    }

    private enum Key: CodingKey { case script, open }

    package let commands: [Command]
    let script: Command?
    let declarations: OrderedDictionary<Kind, [Term]>
    let types: Scope
    let members: [FourCharCode: Scope]
    let contained: [FourCharCode: Scope]
    let properties: Scope
    let enumerators: Scope
    let enumerations: [String: Scope]

    private init(_ parsed: Declarations) {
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

    package convenience init(definition data: Data) throws(AppleEventError) {
        let document = try Result { try XMLDocument(data: data, options: .documentXInclude) }
            .mapError { error in AppleEventError(subject: "scripting definition XML", reason: .foundation(error as NSError)) }.get()
        self.init(Self.parseSdef(document))
    }

    package func encode(to encoder: any Encoder) throws {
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
    // --- [PARSING]

    private static func parseSdef(_ document: XMLDocument) -> Declarations {
        let suites: [XMLElement] = document.rootElement()?.elements(forName: Kind.suite.rawValue) ?? []
        let elements: [XMLElement] = suites.flatMap { suite -> [XMLElement] in
            let children: [XMLElement] = (suite.children ?? []).compactMap { node in node as? XMLElement }
            return [suite] + children
        }
        let kinds = Dictionary(grouping: elements) { element in element.name.flatMap(Kind.init(rawValue:)) }
        func declaredType(_ element: XMLElement) -> (types: Set<String>, list: Bool) {
            let declared = [element] + element.elements(forName: Kind.type.rawValue)
            return (Set(declared.compactMap { type in type[.type] }), declared.contains { type in type[.list] == Attribute.yes })
        }
        func makeTerm(_ element: XMLElement, _ type: (types: Set<String>, list: Bool), members: [Term]) -> Term? {
            let kind = element.name.flatMap(Kind.init(rawValue:))
            let identity: (name: String, code: FourCharCode)? =
                switch (element[.name], element[.code].flatMap(FourCharCode.init(codeString:)), kind) {
                    case (.some(let name), .some(let code), _): (name, code)
                    case (let name, let code, .contents): (name ?? Kind.contents.rawValue, code ?? FourCharCode(pContents))
                    default: nil
                }
            let pluralizes = kind == .recordType || kind == .valueType
            let synonyms = element.elements(forName: Kind.synonym.rawValue)
            let named = synonyms.compactMap { synonym in synonym[.name].map { name in (name: name, plural: synonym[.plural]) } }
            return identity.map { identity in
                let plurals = ([(name: identity.name, plural: element[.plural])] + named).compactMap { entry in pluralizes ? entry.plural ?? entry.name + "s" : entry.plural }
                return Term(
                    name: identity.name,
                    code: identity.code,
                    types: type.types,
                    list: type.list,
                    members: members,
                    synonyms: named.map(\.name) + plurals,
                    codes: synonyms.compactMap { synonym in synonym[.code].flatMap(FourCharCode.init(codeString:)) },
                    hidden: element[.hidden] == Attribute.yes,
                )
            }
        }
        let enumerated: [String: [Term]] = Dictionary(
            kinds[.enumeration, default: []].compactMap { enumeration in
                let items = enumeration.elements(forName: Kind.enumerator.rawValue).compactMap { item in makeTerm(item, ([], false), members: []) }
                return enumeration[.name].map { name in (name, items) }
            },
            uniquingKeysWith: { existing, extra in OrderedSet(existing + extra).elements },
        )
        let enumerations: [Term] = kinds[.enumeration, default: []].compactMap { enumeration in
            let items = enumeration.elements(forName: Kind.enumerator.rawValue).compactMap { item in makeTerm(item, ([], false), members: []) }
            return makeTerm(enumeration, declaredType(enumeration), members: items)
        }
        func typed(_ element: XMLElement) -> Term? {
            let type = declaredType(element)
            return makeTerm(element, type, members: OrderedSet(type.types.sorted().flatMap { type in enumerated[type] ?? [] }).elements)
        }
        func properties(of element: XMLElement) -> [Term] {
            (element.elements(forName: Kind.property.rawValue) + element.elements(forName: Kind.contents.rawValue)).compactMap(typed)
        }
        func respondsTo(of element: XMLElement) -> [String] {
            element.elements(forName: Kind.respondsTo.rawValue).compactMap { node in
                node[.hidden] == Attribute.yes ? nil : (node[.command] ?? node[.name])
            }
        }
        let suiteTerms = kinds[.suite, default: []].compactMap { suite in makeTerm(suite, ([], false), members: []) }
        let recordTypes = kinds[.recordType, default: []].compactMap { record in makeTerm(record, declaredType(record), members: properties(of: record)) }
        let valueTypes = kinds[.valueType, default: []].compactMap { value in makeTerm(value, declaredType(value), members: properties(of: value)) }
        let extensions: [String: ClassExtension] = Dictionary(
            kinds[.classExtension, default: []].compactMap { ext in
                ext[.extends].map { target in
                    (
                        target,
                        ClassExtension(
                            properties: properties(of: ext),
                            elements: ext.elements(forName: Kind.element.rawValue).compactMap { elem in elem[.type] },
                            respondsTo: respondsTo(of: ext),
                        ),
                    )
                }
            },
            uniquingKeysWith: { existing, extra in
                ClassExtension(
                    properties: existing.properties + extra.properties,
                    elements: existing.elements + extra.elements,
                    respondsTo: existing.respondsTo + extra.respondsTo,
                )
            },
        )
        let classes: [DeclaredClass] = kinds[.class, default: []].compactMap { element in
            guard let name = element[.name], let code = element[.code].flatMap(FourCharCode.init(codeString:)) else { return nil }
            let synonyms = element.elements(forName: Kind.synonym.rawValue)
            let term = Term(
                name: name,
                code: code,
                types: [],
                list: false,
                members: properties(of: element),
                codes: synonyms.compactMap { synonym in synonym[.code].flatMap(FourCharCode.init(codeString:)) },
                hidden: element[.hidden] == Attribute.yes,
                elements: element.elements(forName: Kind.element.rawValue).compactMap { elem in elem[.type] },
                respondsTo: respondsTo(of: element),
            )
            return DeclaredClass(
                term: term,
                inherits: element[.inherits],
                plural: element[.plural],
                synonymPlurals: synonyms.compactMap { synonym in synonym[.name].map { name in (name, synonym[.plural]) } },
            )
        }
        let parsedCommands: [Command] = kinds[.command, default: []].compactMap { element in
            guard let name = element[.name], let code = element[.code].flatMap(UInt64.init(codeString:)) else { return nil }
            let resultType = element.elements(forName: Kind.result.rawValue).first.map(declaredType)
            return Command(
                name: name,
                eventClass: AEEventClass(truncatingIfNeeded: code >> 32),
                eventID: AEEventID(truncatingIfNeeded: code),
                parameters: OrderedSet(element.elements(forName: Kind.parameter.rawValue).compactMap(typed)).elements
                    + element.elements(forName: Kind.directParameter.rawValue).map { parameter in Term.direct(declaredType(parameter)) },
                resultTypes: resultType?.types ?? [],
                resultList: resultType?.list ?? false,
                synonyms: element.elements(forName: Kind.synonym.rawValue).compactMap { synonym in synonym[.name] },
                hidden: element[.hidden] == Attribute.yes,
            )
        }
        let recordProperties: [Term] = recordTypes.flatMap(\.members)
        let valueProperties: [Term] = valueTypes.flatMap(\.members)
        let extensionProperties: [Term] = extensions.values.flatMap(\.properties)
        let classProperties: [Term] = classes.flatMap(\.term.members)
        let allProperties: [Term] = recordProperties + valueProperties + extensionProperties + classProperties
        return Declarations(
            suites: suiteTerms,
            commands: parsedCommands,
            classes: classes,
            extensions: extensions,
            recordTypes: recordTypes,
            valueTypes: valueTypes,
            enumerations: enumerations,
            enumerated: enumerated,
            allProperties: allProperties,
        )
    }

    // --- [DEFINITIONS]

    package static func definition(of target: sending NSAppleEventDescriptor, within deadline: Duration? = nil) async throws(AppleEventError) -> Data {
        let request = NSAppleEventDescriptor.event(class: AEEventClass(kASAppleScriptSuite), id: getScriptingDefinitionEvent, target: target)
        return try await NSAppleEventDescriptor.send(request, within: deadline) { reply in (reply.coerce(toDescriptorType: DescType(typeUTF8Text)) ?? reply).data }
    }

    @concurrent
    package static func definition(terminology bundle: URL) async throws(AppleEventError) -> Data {
        let (status, definition): (OSStatus, Data?) = await withTaskExecutorPreference(appleEventQueue) {
            var copied: Unmanaged<CFData>?
            let code: OSStatus = unsafe OSACopyScriptingDefinitionFromURL(bundle as CFURL, Int32(kOSAModeNull), &copied)
            let data: Data? = unsafe copied?.takeRetainedValue() as Data?
            return (code, data)
        }
        guard status == noErr, let definition else { throw AppleEventError(subject: bundle.path(percentEncoded: false), reason: .osa(AppleEventError.Status(status))) }
        return definition
    }

    // --- [COMMANDS]

    func command(_ query: Command.Query?, taking arguments: Set<String>) throws(SearchError) -> Command {
        let matching: (Command) -> Bool =
            switch query {
                case .some(.name(let name)): { command in command.name == name || command.synonyms.contains(name) }
                case .some(.code(let code)): { command in command.code == code }
                case .none: { command in command == self.script }
            }
        let codes: [(argument: String, code: FourCharCode?)] = arguments.map { argument in (argument, FourCharCode(codeString: argument)) }
        let takes: (Command) -> Bool = { command in
            codes.allSatisfy { argument, code in command.parameters.contains { term in term.name == argument || term.synonyms.contains(argument) || term.code == code } }
        }
        let named: [[Command]] = [Command.language, commands].map { scope in scope.filter(matching) }
        let found: [Command] = named.map { scope in scope.filter(takes) }.first { scope in !scope.isEmpty } ?? []
        let kind = query == nil ? "script command" : "command"
        return try SearchError.single(
            found,
            subject: arguments.isEmpty ? kind : "\(kind) (\(arguments.sorted().joined(separator: ", ")))",
            query: query?.description,
            candidates: named.joined().isEmpty
                ? OrderedSet<String>([Command.language, commands].joined().filter { command in takes(command) && !command.hidden }.map(\.name)).elements
                : Scope(named.joined().flatMap(\.parameters)).visibleNames,
            named: \.code.codeString,
        )
        .get()
    }

    // --- [EVENTS]

    private func event(
        _ command: Command,
        arguments: [String: AppleEventValue],
        target: NSAppleEventDescriptor,
    ) throws(AggregateError<AppleEventError>) -> NSAppleEventDescriptor {
        let scopes = [Scope(command.parameters)]
        let event = try AggregateError.traverse(arguments.sorted { left, right in left.key < right.key }) { key, value in
            Result { () throws(AggregateError<AppleEventError>) in
                let term = try Self.resolve(key, in: scopes).get()
                return (term.code, try value.descriptor(as: term.types, in: self))
            }
        }
        .get()
        .reduce(into: NSAppleEventDescriptor.event(class: command.eventClass, id: command.eventID, target: target)) { filled, item in
            filled.setDescriptor(item.1, forKeyword: item.0)
        }
        event.setAttribute(.null(), forKeyword: AEKeyword(keySubjectAttr))
        let direct = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
        let activates: Bool =
            switch (command.eventClass, command.eventID, direct?.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue, direct?.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue) {
                case (AEEventClass(kAEMiscStandards), AEEventID(kAEActivate), _, _), (AEEventClass(kAECoreSuite), AEEventID(kAESetData), FourCharCode(formPropertyID), FourCharCode(pIsFrontProcess)):
                    true
                case (AEEventClass(kAECoreSuite), AEEventID(kAESetData), FourCharCode(formPropertyID), FourCharCode(pProperties)):
                    event.paramDescriptor(forKeyword: AEKeyword(keyAEData))?.forKeyword(FourCharCode(pIsFrontProcess)) != nil
                default: false
            }
        guard !activates else {
            throw AggregateError(first: AppleEventError(subject: "\(command.name) (\(command.code.codeString))", reason: .activating))
        }
        return event
    }

    package func send(
        _ query: Command.Query?,
        arguments: [String: AppleEventValue],
        target: sending NSAppleEventDescriptor,
        within deadline: Duration? = nil,
    ) async throws(AggregateError<AppleEventError>) -> AppleEventValue {
        let command = try AggregateError.lift(Result { () throws(SearchError) in try command(query, taking: Set(arguments.keys)) }) { miss in
            AppleEventError(subject: query?.description ?? miss.subject, reason: .unmatched(miss))
        }.get()
        let event = try event(command, arguments: arguments, target: target)
        do {
            return try await NSAppleEventDescriptor.send(
                event,
                within: deadline,
                formatOffending: { object in
                    switch Result(catching: { try JSONLines.encoder().encode(AppleEventValue(object, in: self)) }) {
                        case .success(let data): String(decoding: data, as: UTF8.self)
                        case .failure(let error): error.localizedDescription
                    }
                },
                reading: { reply in AppleEventValue(reply, in: self) },
            )
        } catch {
            throw AggregateError(first: error)
        }
    }

    // --- [TERMS]

    static func resolve(_ name: String, in scopes: [Scope]) -> Result<Term, AggregateError<AppleEventError>> {
        let named = scopes.lazy.compactMap { scope in scope.byName[name] }.first ?? []
        let codes = named.isEmpty ? [FourCharCode(codeString: name)].compactMap(\.self) : OrderedSet(named.map(\.code)).elements
        return AggregateError.lift(
            SearchError.single(codes, subject: "term", query: name, candidates: OrderedSet(scopes.flatMap(\.visibleNames)).elements, named: \.codeString)
                .map { code in Term(name: name, code: code, types: Set(named.flatMap(\.types)), list: named.contains(where: \.list), members: []) }
        ) { miss in AppleEventError(subject: name, reason: .unmatched(miss)) }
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

    func enumerators(of types: Set<String>) -> Scope {
        let scopes = types.sorted().compactMap { type in enumerations[type] }
        return scopes.count == 1 ? scopes[0] : Scope(scopes.flatMap(\.terms))
    }
}

extension XMLElement {
    fileprivate subscript(_ name: ScriptingDictionary.Attribute) -> String? { attribute(forName: name.rawValue)?.stringValue }
}
