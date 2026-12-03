import AppKit
import CAutomation
import Carbon.OpenScripting
import CasePathsCore
package import CoreServices
package import Encoding
package import Foundation
import OrderedCollections

// --- [CONSTANTS] -----------------------------------------------------------------------

private let getScriptingDefinitionEvent = AEEventID(0x6773_6466)

private let cocoaNumberCodes: [String: DescType] = [
    "NSNumber": DescType(typeSInt32), "NSNumber<Bool>": DescType(typeBoolean), "NSNumber<Short>": DescType(typeSInt16), "NSNumber<Int>": DescType(typeSInt32),
    "NSNumber<Long>": DescType(typeSInt32), "NSNumber<UnsignedInt>": DescType(typeUInt32), "NSNumber<UnsignedLong>": DescType(typeUInt32),
    "NSNumber<LongLong>": DescType(typeSInt64), "NSNumber<Float>": DescType(typeIEEE32BitFloatingPoint), "NSNumber<Double>": DescType(typeIEEE64BitFloatingPoint),
    "NSNumber<TypeCode>": DescType(typeType), "NSString<FilePath>": DescType(typeAlias),
]

private let cachedSystemTypes: (byCode: [FourCharCode: String], cocoa: [String: String]) = {
    let compatibility: [FourCharCode: String] =
        Bundle(identifier: "com.apple.openscripting")?.url(forResource: "Compatibility", withExtension: "sdef")
        .flatMap { url in try? Data(contentsOf: url) }
        .flatMap { data in try? ScriptingDictionary(definition: data) }
        .map { dictionary in dictionary.types.byCode.compactMapValues { terms in terms.first?.name } } ?? [:]
    let intrinsics: [String: String] =
        Bundle(for: NSScriptSuiteRegistry.self).url(forResource: "Intrinsics", withExtension: "sdef")
        .flatMap { url in try? Data(contentsOf: url) }
        .flatMap { data in try? XMLDocument(data: data) }
        .map { document in
            let rows: [(cocoa: String, name: String)] = (document.rootElement()?.elements(forName: "suite") ?? []).flatMap { suite in
                suite.elements(forName: "value-type").compactMap { type in
                    switch (type.elements(forName: "cocoa").first?.attribute(forName: "class")?.stringValue, type.attribute(forName: "name")?.stringValue) {
                        case (.some(let cocoa), .some(let name)): (cocoa: cocoa, name: name)
                        default: nil
                    }
                }
            }
            return Dictionary(grouping: rows, by: \.cocoa).compactMapValues { matches in matches.count == 1 ? matches.first?.name : nil }
        } ?? [:]
    return (compatibility, intrinsics)
}()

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
        case synonym
        case type
    }

    enum Attribute: String {
        case name, code, type, list, hidden, plural, inherits, extends
        static let yes = "yes"
    }

    enum Primitive: String {
        case any, alias, date, file, integer, specifier, text, type
        case fileSpecification = "file specification"
    }

    package struct Term: Encodable, Hashable, Sendable {
        let name: String
        package let code: FourCharCode
        let types: Set<String>
        let list: Bool
        let members: [Self]
        var synonyms: [String] = []
        var codes: [FourCharCode] = []
        var hidden = false
        var elements: [String] = []

        static func direct(_ type: (types: Set<String>, list: Bool)) -> Self { Self(name: "direct", code: AEKeyword(keyDirectObject), types: type.types, list: type.list, members: []) }

        var isDirect: Bool { code == AEKeyword(keyDirectObject) }

        var primitives: Set<Primitive> { Set(types.compactMap(Primitive.init(rawValue:))) }

        var acceptsText: Bool { !primitives.isDisjoint(with: [.text, .any]) }

        private enum Key: CodingKey { case name, code }

        package func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: Key.self)
            try fields.encode(name, forKey: .name)
            try fields.encode(code.codeString, forKey: .code)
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

        let name: String
        package let eventClass: AEEventClass
        package let eventID: AEEventID
        package let parameters: [Term]
        var synonyms: [String] = []
        var hidden = false

        private enum Key: CodingKey { case name, code, parameters, types, list, enumerators }

        var code: UInt64 { UInt64(eventClass) << 32 | UInt64(eventID) }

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
    }

    fileprivate struct DeclaredClass {
        let name: String
        let code: FourCharCode
        let inherits: String?
        let plural: String?
        let synonyms: [(name: String, plural: String?)]
        let codes: [FourCharCode]
        let hidden: Bool
        let properties: [Term]
        let elements: [String]
    }

    fileprivate struct Declarations {
        var suites: [Term] = []
        var commands: [Command] = []
        var classes: [DeclaredClass] = []
        var extensions: [String: (properties: [Term], elements: [String])] = [:]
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
        let classesByName = Dictionary(grouping: parsed.classes, by: \.name)
        func lineage(of cls: DeclaredClass) -> [DeclaredClass] {
            var visited: Set<String> = [cls.name]
            var queue: [DeclaredClass] = [cls]
            var index = 0
            while index < queue.count {
                if let parentName = queue[index].inherits, let parents = classesByName[parentName] {
                    for parent in parents where visited.insert(parent.name).inserted { queue.append(parent) }
                }
                index += 1
            }
            return queue
        }
        let classTerms: [Term] = OrderedSet(
            parsed.classes.map { cls in
                let ancestors = lineage(of: cls)
                let props = OrderedSet(ancestors.flatMap { ancestor in ancestor.properties + (parsed.extensions[ancestor.name]?.properties ?? []) }).elements
                let elems = ancestors.flatMap { ancestor in ancestor.elements + (parsed.extensions[ancestor.name]?.elements ?? []) }
                let plurals: [String] = ([(name: cls.name, plural: cls.plural)] + cls.synonyms).map { entry in entry.plural ?? entry.name + "s" }
                return Term(
                    name: cls.name,
                    code: cls.code,
                    types: [],
                    list: false,
                    members: props,
                    synonyms: cls.synonyms.map(\.name) + plurals,
                    codes: cls.codes,
                    hidden: cls.hidden,
                    elements: elems,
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

    package convenience init(definition data: Data) throws(AppleEventFailure) {
        let document = try Result { try XMLDocument(data: data, options: .documentXInclude) }
            .mapError { error in AppleEventFailure(subject: "scripting definition XML", reason: .foundation(error as NSError)) }.get()
        self.init(Self.parseSdef(document))
    }

    package convenience init(suites bundle: Bundle) throws(AppleEventFailure) {
        self.init(try Self.parseSuites(bundle))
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

private final class ScriptSuite: Decodable {
    private enum CodingKeys: String, CodingKey {
        case name = "Name"
        case appleEventCode = "AppleEventCode"
        case appleEventClassCode = "AppleEventClassCode"
        case superclass = "Superclass"
        case type = "Type"
        case classes = "Classes"
        case commands = "Commands"
        case enumerations = "Enumerations"
        case enumerators = "Enumerators"
        case synonyms = "Synonyms"
        case valueTypes = "ValueTypes"
        case attributes = "Attributes"
        case toOneRelationships = "ToOneRelationships"
        case toManyRelationships = "ToManyRelationships"
        case arguments = "Arguments"
        case unnamedArgument = "UnnamedArgument"
    }

    let name: String?
    let appleEventCode: String?
    let appleEventClassCode: String?
    let superclass: String?
    let type: String?
    let classes: [String: ScriptSuite]?
    let commands: [String: ScriptSuite]?
    let enumerations: [String: ScriptSuite]?
    let enumerators: [String: String]?
    let synonyms: [String: String]?
    let valueTypes: [String: String]?
    let attributes: [String: ScriptSuite]?
    let toOneRelationships: [String: ScriptSuite]?
    let toManyRelationships: [String: ScriptSuite]?
    let arguments: [String: ScriptSuite]?
    let unnamedArgument: ScriptSuite?
}

private struct ScriptTerminology: Decodable {
    private enum CodingKeys: String, CodingKey {
        case name = "Name"
        case pluralName = "PluralName"
        case classes = "Classes"
        case commands = "Commands"
        case enumerations = "Enumerations"
        case synonyms = "Synonyms"
        case attributes = "Attributes"
        case toOneRelationships = "ToOneRelationships"
        case toManyRelationships = "ToManyRelationships"
        case arguments = "Arguments"
    }

    let name: String?
    let pluralName: String?
    let classes: [String: Self]?
    let commands: [String: Self]?
    let enumerations: [String: [String: Self]]?
    let synonyms: [String: Self]?
    let attributes: [String: Self]?
    let toOneRelationships: [String: Self]?
    let toManyRelationships: [String: Self]?
    let arguments: [String: Self]?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ScriptingDictionary {
    // --- [PARSING]

    private static func parseSdef(_ document: XMLDocument) -> Declarations {
        let suiteElements: [XMLElement] = document.rootElement()?.elements(forName: Kind.suite.rawValue) ?? []
        var elements: [XMLElement] = []
        for suite in suiteElements {
            elements.append(suite)
            for child in suite.children ?? [] {
                if let element = child as? XMLElement { elements.append(element) }
            }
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
        var parsed = Declarations()
        for enumeration in kinds[.enumeration, default: []] {
            let items = enumeration.elements(forName: Kind.enumerator.rawValue).compactMap { item in makeTerm(item, ([], false), members: []) }
            if let name = enumeration[.name] { parsed.enumerated[name] = OrderedSet((parsed.enumerated[name] ?? []) + items).elements }
            if let term = makeTerm(enumeration, declaredType(enumeration), members: items) { parsed.enumerations.append(term) }
        }
        func typed(_ element: XMLElement) -> Term? {
            let type = declaredType(element)
            return makeTerm(element, type, members: OrderedSet(type.types.sorted().flatMap { type in parsed.enumerated[type] ?? [] }).elements)
        }
        func properties(of element: XMLElement) -> [Term] {
            let props = (element.elements(forName: Kind.property.rawValue) + element.elements(forName: Kind.contents.rawValue)).compactMap(typed)
            parsed.allProperties.append(contentsOf: props)
            return props
        }
        parsed.suites = kinds[.suite, default: []].compactMap { suite in makeTerm(suite, ([], false), members: []) }
        parsed.recordTypes = kinds[.recordType, default: []].compactMap { record in makeTerm(record, declaredType(record), members: properties(of: record)) }
        parsed.valueTypes = kinds[.valueType, default: []].compactMap { value in makeTerm(value, declaredType(value), members: properties(of: value)) }
        for ext in kinds[.classExtension, default: []] {
            guard let target = ext[.extends] else { continue }
            var existing = parsed.extensions[target] ?? ([], [])
            existing.properties.append(contentsOf: properties(of: ext))
            existing.elements.append(contentsOf: ext.elements(forName: Kind.element.rawValue).compactMap { elem in elem[.type] })
            parsed.extensions[target] = existing
        }
        parsed.classes = kinds[.class, default: []].compactMap { element in
            guard let name = element[.name], let code = element[.code].flatMap(FourCharCode.init(codeString:)) else { return nil }
            let synonyms = element.elements(forName: Kind.synonym.rawValue)
            return DeclaredClass(
                name: name,
                code: code,
                inherits: element[.inherits],
                plural: element[.plural],
                synonyms: synonyms.compactMap { synonym in synonym[.name].map { name in (name, synonym[.plural]) } },
                codes: synonyms.compactMap { synonym in synonym[.code].flatMap(FourCharCode.init(codeString:)) },
                hidden: element[.hidden] == Attribute.yes,
                properties: properties(of: element),
                elements: element.elements(forName: Kind.element.rawValue).compactMap { elem in elem[.type] },
            )
        }
        parsed.commands = kinds[.command, default: []].compactMap { element in
            guard let name = element[.name], let code = element[.code].flatMap(UInt64.init(codeString:)) else { return nil }
            return Command(
                name: name,
                eventClass: AEEventClass(truncatingIfNeeded: code >> 32),
                eventID: AEEventID(truncatingIfNeeded: code),
                parameters: OrderedSet(element.elements(forName: Kind.parameter.rawValue).compactMap(typed)).elements
                    + element.elements(forName: Kind.directParameter.rawValue).map { parameter in Term.direct(declaredType(parameter)) },
                synonyms: element.elements(forName: Kind.synonym.rawValue).compactMap { synonym in synonym[.name] },
                hidden: element[.hidden] == Attribute.yes,
            )
        }
        return parsed
    }

    private static func parseSuites(_ bundle: Bundle) throws(AppleEventFailure) -> Declarations {
        let foundation = Bundle(for: NSScriptSuiteRegistry.self)
        func decodePlist<Value: Decodable>(_ file: URL, as type: Value.Type) throws(AppleEventFailure) -> Value {
            do { return try PropertyListDecoder().decode(type, from: Data(contentsOf: file)) } catch {
                throw AppleEventFailure(subject: file.path(percentEncoded: false), reason: .foundation(error as NSError))
            }
        }
        func entries<Value>(_ table: [String: Value]?) -> [(key: String, value: Value)] { (table ?? [:]).sorted { left, right in left.key < right.key } }
        var suites: [(name: String, declared: ScriptSuite, terms: ScriptTerminology?)] = []
        for owner in [foundation, Bundle(for: NSApplication.self), bundle] {
            let files = (owner.urls(forResourcesWithExtension: "scriptSuite", subdirectory: nil) ?? []).sorted { left, right in left.lastPathComponent < right.lastPathComponent }
            for file in files {
                let stem = file.deletingPathExtension().lastPathComponent
                let declared = try decodePlist(file, as: ScriptSuite.self)
                let terms: ScriptTerminology? =
                    if let url = owner.url(forResource: stem, withExtension: "scriptTerminology") {
                        try decodePlist(url, as: ScriptTerminology.self)
                    } else {
                        nil
                    }
                suites.append((declared.name ?? stem, declared, terms))
            }
        }
        var classNames: [String: String] = [:]
        var classCodes: [String: String] = [:]
        var codeNames: [String: String] = [:]
        var enumCodes: [String: String] = [:]
        var valueTypes: [String: FourCharCode] = [:]
        for suite in suites {
            for (key, cocoa) in entries(suite.declared.classes) {
                let name = suite.terms?.classes?[key]?.name ?? key
                for lookup in [suite.name + "." + key, key] {
                    if classNames[lookup] == nil { classNames[lookup] = name }
                    if let code = cocoa.appleEventCode, classCodes[lookup] == nil { classCodes[lookup] = code }
                }
                if let code = cocoa.appleEventCode, codeNames[code] == nil { codeNames[code] = name }
            }
            for (code, _) in entries(suite.declared.synonyms) where codeNames[code] == nil {
                codeNames[code] = suite.terms?.synonyms?[code]?.name ?? code
            }
            for (key, cocoa) in entries(suite.declared.enumerations) {
                let code = cocoa.appleEventCode ?? key
                for lookup in [suite.name + "." + key, key] where enumCodes[lookup] == nil { enumCodes[lookup] = code }
            }
            for (cocoa, rawCode) in entries(suite.declared.valueTypes) {
                if let code = FourCharCode(codeString: rawCode), valueTypes[cocoa] == nil { valueTypes[cocoa] = code }
            }
        }
        let spelling = /(?<base>[\w.]+)(?:<(?<tag>[\w.]+)>)?/
        func resolved(_ cocoa: String?) -> (type: String, list: Bool) {
            let parts = cocoa.flatMap { text in text.wholeMatch(of: spelling) }
            let base = parts.map { match in String(match.output.base) }
            let tag = parts?.output.tag.map(String.init)
            let numbered = cocoa.flatMap { text in cocoaNumberCodes[text] }.flatMap { code in cachedSystemTypes.byCode[code] }
            let tagged = tag.flatMap { tag in enumCodes[tag] ?? valueTypes[tag].flatMap { code in cachedSystemTypes.byCode[code] } }
            let classed = base.flatMap { base in classNames[base] ?? cachedSystemTypes.cocoa[base] }
            return (numbered ?? tagged ?? classed ?? Primitive.any.rawValue, base == "NSArray")
        }
        var parsed = Declarations()
        for (_, declared, terms) in suites {
            for (key, cocoa) in entries(declared.enumerations) {
                let items: [Term] = entries(cocoa.enumerators).compactMap { item, code in
                    FourCharCode(codeString: code).map { code in Term(name: terms?.enumerations?[key]?[item]?.name ?? item, code: code, types: [], list: false, members: []) }
                }
                let enumName = cocoa.appleEventCode ?? key
                parsed.enumerated[enumName] = OrderedSet((parsed.enumerated[enumName] ?? []) + items).elements
                if let code = cocoa.appleEventCode.flatMap(FourCharCode.init(codeString:)) {
                    parsed.enumerations.append(Term(name: enumName, code: code, types: [], list: false, members: items))
                }
            }
        }
        func makeTyped(name: String, code: FourCharCode, cocoa: String?, hidden: Bool = false) -> Term {
            let (type, list) = resolved(cocoa)
            return Term(name: name, code: code, types: [type], list: list, members: parsed.enumerated[type] ?? [], hidden: hidden)
        }
        for (suiteName, declared, terms) in suites {
            if let code = declared.appleEventCode.flatMap(FourCharCode.init(codeString:)) {
                parsed.suites.append(Term(name: terms?.name ?? suiteName, code: code, types: [], list: false, members: [], hidden: terms == nil))
            }
            for (key, cocoa) in entries(declared.classes) {
                let named = terms?.classes?[key]
                var props: [Term] = []
                for (keys, termMap) in [(cocoa.attributes, named?.attributes), (cocoa.toOneRelationships, named?.toOneRelationships)] {
                    for (propKey, propDecl) in entries(keys) {
                        guard let code = propDecl.appleEventCode.flatMap(FourCharCode.init(codeString:)) else { continue }
                        let term = termMap?[propKey]
                        props.append(makeTyped(name: term?.name ?? propKey, code: code, cocoa: propDecl.type, hidden: term == nil))
                    }
                }
                parsed.allProperties.append(contentsOf: props)
                let elems = entries(cocoa.toManyRelationships).map { _, rel in rel.appleEventCode.flatMap { code in codeNames[code] } ?? resolved(rel.type).type }
                let inheritedCode = cocoa.superclass.flatMap { superclass in classCodes[superclass] }
                let inherited = cocoa.superclass.flatMap { superclass in classNames[superclass] }
                if cocoa.appleEventCode == nil || cocoa.appleEventCode == inheritedCode, let extended = inherited {
                    var existing = parsed.extensions[extended] ?? ([], [])
                    existing.properties.append(contentsOf: props)
                    existing.elements.append(contentsOf: elems)
                    parsed.extensions[extended] = existing
                } else if let code = cocoa.appleEventCode.flatMap(FourCharCode.init(codeString:)) {
                    parsed.classes.append(
                        DeclaredClass(
                            name: named?.name ?? key,
                            code: code,
                            inherits: inherited,
                            plural: named?.pluralName,
                            synonyms: [],
                            codes: [],
                            hidden: named == nil,
                            properties: props,
                            elements: elems,
                        )
                    )
                }
            }
            for (codeString, synonym) in entries(declared.synonyms) {
                guard let code = FourCharCode(codeString: codeString) else { continue }
                let named = terms?.synonyms?[codeString]
                parsed.classes.append(
                    DeclaredClass(
                        name: named?.name ?? codeString,
                        code: code,
                        inherits: classNames[synonym],
                        plural: named?.pluralName,
                        synonyms: [],
                        codes: [],
                        hidden: named == nil,
                        properties: [],
                        elements: [],
                    )
                )
            }
            for (key, cocoa) in entries(declared.commands) {
                let codeString = [cocoa.appleEventClassCode, cocoa.appleEventCode].compactMap(\.self).joined()
                guard let code = UInt64(codeString: codeString) else { continue }
                let named = terms?.commands?[key]
                let direct: [Term] =
                    cocoa.unnamedArgument.map { arg in
                        let (type, list) = resolved(arg.type)
                        return [Term.direct(([type], list))]
                    } ?? []
                let params: [Term] = entries(cocoa.arguments).compactMap { argKey, argDecl in
                    argDecl.appleEventCode.flatMap(FourCharCode.init(codeString:)).map { code in makeTyped(name: named?.arguments?[argKey]?.name ?? argKey, code: code, cocoa: argDecl.type) }
                }
                parsed.commands.append(
                    Command(
                        name: named?.name ?? key,
                        eventClass: AEEventClass(truncatingIfNeeded: code >> 32),
                        eventID: AEEventID(truncatingIfNeeded: code),
                        parameters: OrderedSet(params).elements + direct,
                        hidden: named == nil,
                    )
                )
            }
        }
        return parsed
    }

    // --- [DEFINITIONS]

    package static func definition(of target: sending NSAppleEventDescriptor) async throws(AppleEventFailure) -> Data {
        let request = NSAppleEventDescriptor(
            eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: getScriptingDefinitionEvent,
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID),
        )
        return try await NSAppleEventDescriptor.send(request, within: NSAppleEventDescriptor.replyDeadline) { reply in (reply.coerce(toDescriptorType: DescType(typeUTF8Text)) ?? reply).data }
    }

    @concurrent
    package static func definition(terminology resource: URL) async throws(AppleEventFailure) -> Data {
        let (files, subject) = (FileManager.default, resource.path(percentEncoded: false))
        let folder: URL
        do {
            folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: files.temporaryDirectory, create: true)
        } catch {
            throw AppleEventFailure(subject: subject, reason: .foundation(error as NSError))
        }
        let bundle = folder.appending(component: resource.deletingPathExtension().lastPathComponent)
        let staged = Result { () throws(any Error) in
            try files.createDirectory(at: bundle.appending(component: "Resources"), withIntermediateDirectories: true)
            try files.copyItem(at: resource, to: bundle.appending(components: "Resources", resource.lastPathComponent))
        }
        let (status, definition): (OSStatus, Data?) =
            switch staged {
                case .success:
                    await withTaskExecutorPreference(appleEventQueue) {
                        var copied: Data?
                        let code = osaCopyScriptingDefinition(at: bundle) { data in copied = data }
                        return (code, copied)
                    }
                case .failure: (noErr, nil)
            }
        switch (staged, Result { () throws(any Error) in try files.removeItem(at: folder) }) {
            case (.failure(let error), _), (.success, .failure(let error)): throw AppleEventFailure(subject: subject, reason: .foundation(error as NSError))
            case (.success, .success): break
        }
        guard status == noErr, let definition else { throw AppleEventFailure(subject: subject, reason: .osa(AppleEventFailure.Status(status))) }
        return definition
    }

    // --- [COMMANDS]

    func command(_ query: Command.Query?, taking arguments: Set<String>) throws(Unmatched) -> Command {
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
        return try Unmatched.single(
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

    func event(
        _ command: Command,
        arguments: [String: AppleEventValue],
        target: NSAppleEventDescriptor,
    ) throws(AggregateError<AppleEventFailure>) -> NSAppleEventDescriptor {
        let event = try record(
            arguments,
            in: [Scope(command.parameters)],
            into: NSAppleEventDescriptor(
                eventClass: command.eventClass,
                eventID: command.eventID,
                targetDescriptor: target,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID),
            ),
        )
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
            throw AggregateError(first: AppleEventFailure(subject: "\(command.name) (\(command.code.codeString))", reason: .activating))
        }
        return event
    }

    package func send(
        _ query: Command.Query?,
        arguments: [String: AppleEventValue],
        target: sending NSAppleEventDescriptor,
        within deadline: Duration = NSAppleEventDescriptor.replyDeadline,
    ) async throws(AggregateError<AppleEventFailure>) -> AppleEventValue {
        let command = try Result { () throws(Unmatched) in try command(query, taking: Set(arguments.keys)) }
            .aggregated { miss in AppleEventFailure(subject: query?.description ?? miss.subject, reason: .unmatched(miss)) }.get()
        let event = try event(command, arguments: arguments, target: target)
        do {
            return try await NSAppleEventDescriptor.send(
                event,
                within: deadline,
                formatOffending: { object in (try? JSONEncoder.jsonLines.encode(AppleEventValue(object, in: self))).map { data in String(decoding: data, as: UTF8.self) } },
                reading: { reply in AppleEventValue(reply, in: self) },
            )
        } catch {
            throw AggregateError(first: error)
        }
    }

    func record(_ fields: [String: AppleEventValue], in scopes: [Scope], into descriptor: NSAppleEventDescriptor) throws(AggregateError<AppleEventFailure>) -> NSAppleEventDescriptor {
        try AggregateError.traverse(fields.sorted { left, right in left.key < right.key }) { key, value in
            Result { () throws(AggregateError<AppleEventFailure>) in
                let term = try Self.resolve(key, in: scopes).get()
                return (term.code, try value.descriptor(as: term.types, in: self))
            }
        }
        .get()
        .reduce(into: descriptor) { filled, item in filled.setDescriptor(item.1, forKeyword: item.0) }
    }

    // --- [TERMS]

    static func resolve(_ name: String, in scopes: [Scope]) -> Result<Term, AggregateError<AppleEventFailure>> {
        let named = scopes.lazy.compactMap { scope in scope.byName[name] }.first ?? []
        let codes = named.isEmpty ? [FourCharCode(codeString: name)].compactMap(\.self) : OrderedSet(named.map(\.code)).elements
        return Unmatched.single(codes, subject: "term", query: name, candidates: OrderedSet(scopes.flatMap(\.visibleNames)).elements, named: \.codeString)
            .map { code in Term(name: name, code: code, types: Set(named.flatMap(\.types)), list: named.contains(where: \.list), members: []) }
            .aggregated { miss in AppleEventFailure(subject: name, reason: .unmatched(miss)) }
    }

    static func name(of code: FourCharCode, in scopes: [Scope]) -> String {
        let found: [Term] = scopes.lazy.compactMap { scope in scope.byCode[code] }.first ?? []
        for term in found {
            let matched = scopes.lazy.compactMap { scope in scope.byName[term.name] }.first ?? []
            if !matched.isEmpty, matched.allSatisfy({ candidate in candidate.code == term.code }) { return term.name }
        }
        return code.codeString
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
    // --- [ATTRIBUTES]

    fileprivate subscript(_ name: ScriptingDictionary.Attribute) -> String? { attribute(forName: name.rawValue)?.stringValue }
}

extension FixedWidthInteger where Self: UnsignedInteger {
    // --- [CODES]

    init?(codeString text: String) {
        let width = Self.bitWidth / 8
        let hex: [UInt8]? = text.utf8.count == 2 + 2 * width && text.hasPrefix("0x") ? [UInt8](hexEncoded: text.dropFirst(2)) : nil
        switch hex ?? (text.unicodeScalars.count == width ? text.data(using: .macOSRoman).map { data in [UInt8](data) } : nil) {
            case .some(let bytes) where bytes.count == width: self = bytes.reduce(0) { code, byte in code << 8 | Self(byte) }
            case .some, .none: return nil
        }
    }

    var codeString: String {
        let bytes = stride(from: Self.bitWidth - 8, through: 0, by: -8).map { shift in UInt8(truncatingIfNeeded: self >> shift) }
        return (bytes.contains { byte in byte < 0x20 || byte == 0x7F } ? nil : String(bytes: bytes, encoding: .macOSRoman)) ?? "0x" + bytes.hexEncoded(uppercase: true)
    }
}
