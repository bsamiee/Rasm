internal import CoreServices.AE
internal import Errors
internal import Foundation
internal import OrderedCollections

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ScriptingDictionary {
    static func parseSdef(data: Data) throws(DomainError<AppleEventReason>) -> Declarations {
        do {
            let document = try XMLDocument(data: data, options: .documentXInclude)
            return parseSdef(document)
        } catch {
            throw DomainError<AppleEventReason>(subject: "scripting definition XML", reason: .foundation(error as NSError))
        }
    }

    private static func parseSdef(_ document: XMLDocument) -> Declarations {
        let suites: [XMLElement] = document.rootElement()?.elements(forName: Kind.suite.rawValue) ?? []
        let elements: [XMLElement] = suites.flatMap { suite -> [XMLElement] in
            let children: [XMLElement] = (suite.children ?? []).compactMap { node in node as? XMLElement }
            return [suite] + children
        }
        let kinds = Dictionary(grouping: elements) { element in element.name.flatMap(Kind.init(rawValue:)) }
        func declaredType(_ element: XMLElement) -> (types: Set<TypeName>, list: Bool) {
            let declared = [element] + element.elements(forName: Kind.type.rawValue)
            let names: [TypeName] = declared.compactMap { type in type[.type].map { raw in TypeName(raw) } }
            let isList: Bool = declared.contains { type in type[.list] == Attribute.yes }
            return (Set(names), isList)
        }
        func makeTerm(_ element: XMLElement, _ type: (types: Set<TypeName>, list: Bool), members: [Term]) -> Term? {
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
            return makeTerm(element, type, members: OrderedSet(type.types.sorted().flatMap { type in enumerated[type.rawValue] ?? [] }).elements)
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
}

extension XMLElement {
    fileprivate subscript(_ name: ScriptingDictionary.Attribute) -> String? {
        attribute(forName: name.rawValue)?.stringValue
    }
}
