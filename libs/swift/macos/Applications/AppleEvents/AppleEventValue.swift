internal import Algorithms
internal import Carbon.OpenScripting
public import CasePaths
internal import CasePathsCore
public import CoreServices.AE
internal import Encoding
public import Foundation
internal import Search

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup public enum AppleEventValue: Sendable {
    public enum KeyForm: String, CaseIterable, Codable, Sendable {
        case property
        case index
        case name
        case id
        case relative
        case range
        case test
        case whose

        var code: DescType {
            switch self {
            case .property: DescType(formPropertyID)
            case .index: DescType(formAbsolutePosition)
            case .name: DescType(formName)
            case .id: DescType(formUniqueID)
            case .relative: DescType(formRelativePosition)
            case .range: DescType(formRange)
            case .test: DescType(formTest)
            case .whose: DescType(formWhose)
            }
        }
    }

    package enum Ordinal: String, CaseIterable, Sendable {
        case first
        case middle
        case last
        case any
        case every
        case next
        case previous

        var traits: (form: KeyForm, type: DescType, code: FourCharCode) {
            switch self {
            case .first: (.index, DescType(typeAbsoluteOrdinal), FourCharCode(kAEFirst))
            case .middle: (.index, DescType(typeAbsoluteOrdinal), FourCharCode(kAEMiddle))
            case .last: (.index, DescType(typeAbsoluteOrdinal), FourCharCode(kAELast))
            case .any: (.index, DescType(typeAbsoluteOrdinal), FourCharCode(kAEAny))
            case .every: (.index, DescType(typeAbsoluteOrdinal), FourCharCode(kAEAll))
            case .next: (.relative, DescType(typeEnumerated), FourCharCode(kAENext))
            case .previous: (.relative, DescType(typeEnumerated), FourCharCode(kAEPrevious))
            }
        }

        var key: NSAppleEventDescriptor? { NSAppleEventDescriptor(descriptorType: traits.type, data: NSAppleEventDescriptor(enumCode: traits.code).data) }

        package func specifier(_ desired: DescType, in container: NSAppleEventDescriptor = .null()) -> NSAppleEventDescriptor? {
            key.flatMap { key in NSAppleEventDescriptor.specifier(desired, form: traits.form, key: key, in: container) }
        }
    }

    case null
    case bool(Bool)
    case number(Double)
    case text(String)
    case list([Self])
    case record(type: DescType, fields: [String: Self])
    case type(String)
    case enumerator(String)
    case date(Date)
    case file(URL)
    indirect case specifier(class: String, form: KeyForm, key: Self, container: Self)
    case opaque(type: DescType, data: Data, value: String?)
}

extension AppleEventValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByArrayLiteral {
    public init(stringLiteral value: String) { self = .text(value) }

    public init(booleanLiteral value: Bool) { self = .bool(value) }

    public init(integerLiteral value: Int) { self = .number(Double(value)) }

    public init(floatLiteral value: Double) { self = .number(value) }

    public init(arrayLiteral elements: Self...) { self = .list(elements) }
}

extension AppleEventValue: Codable {
    private enum Tag: String, Codable {
        case record
        case type
        case enumerator
        case date
        case file
        case specifier
        case opaque
    }

    private enum Key: String, CodingKey {
        case tag = "_tag"
        case fields
        case name
        case date
        case url
        case `class`
        case form
        case key
        case container
        case type
        case data
        case value
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        let primitive: Self? =
            try value.decodeNil()
            ? .null
            : value.decodeIfMatching(Bool.self).map(Self.bool) ?? value.decodeIfMatching(Double.self).map(Self.number) ?? value.decodeIfMatching(String.self).map(Self.text)
                ?? value.decodeIfMatching([Self].self).map(Self.list)
        self = try primitive ?? Self(tagged: decoder.container(keyedBy: Key.self), untagged: value)
    }

    private init(tagged fields: KeyedDecodingContainer<Key>, untagged value: any SingleValueDecodingContainer) throws(any Error) {
        let tag = try fields.decodeIfPresent(Tag.self, forKey: .tag)
        self =
            switch tag {
            case .none: try .record(type: DescType(typeAERecord), fields: value.decode([String: Self].self))
            case .record: try .record(type: Self.code(in: fields), fields: fields.decode([String: Self].self, forKey: .fields))
            case .type: try .type(fields.decode(String.self, forKey: .name))
            case .enumerator: try .enumerator(fields.decode(String.self, forKey: .name))
            case .date: try .date(Date(fields.decode(String.self, forKey: .date), strategy: .iso8601))
            case .file: try .file(fields.decode(URL.self, forKey: .url))
            case .specifier:
                try .specifier(
                    class: fields.decode(String.self, forKey: .class), form: fields.decode(KeyForm.self, forKey: .form), key: fields.decode(Self.self, forKey: .key),
                    container: fields.decodeIfPresent(Self.self, forKey: .container) ?? .null)
            case .opaque: try .opaque(type: Self.code(in: fields), data: fields.decode(Data.self, forKey: .data), value: fields.decodeIfPresent(String.self, forKey: .value))
            }
    }

    private static func code(in fields: KeyedDecodingContainer<Key>) throws(any Error) -> DescType {
        let text = try fields.decode(String.self, forKey: .type)
        return switch DescType(codeString: text) {
        case let code?: code
        case nil: throw DecodingError.dataCorruptedError(forKey: .type, in: fields, debugDescription: "invalid four-character code: \(text)")
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        switch self {
        case .null: try Never?.none.encode(to: encoder)
        case .bool(let value): try value.encode(to: encoder)
        case .number(let value): try value.encode(to: encoder)
        case .text(let value): try value.encode(to: encoder)
        case .list(let items): try items.encode(to: encoder)
        case .record(DescType(typeAERecord), let entries) where entries[Key.tag.rawValue] == nil: try entries.encode(to: encoder)
        case .record(let type, let entries): try Self.tagged(.record, [.type: type.codeString, .fields: entries], to: encoder)
        case .type(let name): try Self.tagged(.type, [.name: name], to: encoder)
        case .enumerator(let name): try Self.tagged(.enumerator, [.name: name], to: encoder)
        case .date(let date): try Self.tagged(.date, [.date: date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))], to: encoder)
        case .file(let url): try Self.tagged(.file, [.url: url], to: encoder)
        case .specifier(let desiredClass, let form, let key, let container): try Self.tagged(.specifier, [.class: desiredClass, .form: form, .key: key, .container: container], to: encoder)
        case .opaque(let type, let data, let value): try Self.tagged(.opaque, [.type: type.codeString, .data: data, .value: value], to: encoder)
        }
    }

    private static func tagged(_ tag: Tag, _ fields: KeyValuePairs<Key, (any Encodable)?>, to encoder: any Encoder) throws(any Error) {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(tag, forKey: .tag)
        try fields.forEach { key, value in
            switch value {
            case let value?: try container.encode(value, forKey: key)
            case nil: ()
            }
        }
    }
}

extension AppleEventValue {

    // --- [DECODING]

    private static let maximumDepth = 128

    init(_ descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary, depth: Int = 0) {
        let decoded: Self? =
            switch descriptor.descriptorType {
            case _ where depth > Self.maximumDepth: nil
            case DescType(typeObjectSpecifier): Self.specifierValue(of: descriptor, in: dictionary, depth: depth)
            case DescType(typeNull): .null
            case DescType(typeType) where descriptor.typeCodeValue == FourCharCode(cMissingValue): .null
            case DescType(typeTrue): .bool(true)
            case DescType(typeFalse): .bool(false)
            case DescType(typeBoolean): .bool(descriptor.booleanValue)
            case DescType(typeSInt64): Self.exactNumber(Int64.self, from: descriptor)
            case DescType(typeUInt64): Self.exactNumber(UInt64.self, from: descriptor)
            case DescType(typeSInt16), DescType(typeUInt16), DescType(typeSInt32), DescType(typeUInt32), DescType(typeIEEE32BitFloatingPoint), DescType(typeIEEE64BitFloatingPoint),
                DescType(typeFixed):
                descriptor.coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint)).flatMap { real in real.doubleValue.isFinite ? Self.number(real.doubleValue) : nil }
            case DescType(type128BitFloatingPoint), DescType(typeDecimalStruct), DescType(typeLongFixed): nil
            case DescType(typeChar), DescType(typeCString), DescType(typePString), DescType(typeUnicodeText), DescType(typeUTF8Text), DescType(typeUTF16ExternalRepresentation),
                DescType(typeStyledText), DescType(typeIntlText):
                descriptor.stringValue.map(Self.text)
            case DescType(typeAEList): Self.listValue(of: descriptor, in: dictionary, depth: depth)
            case DescType(typeType), DescType(typeKeyword): .type(ScriptingDictionary.name(of: descriptor.typeCodeValue, in: [dictionary.types, dictionary.properties]))
            case DescType(typeEnumerated): .enumerator(ScriptingDictionary.name(of: descriptor.enumCodeValue, in: [dictionary.enumerators]))
            case DescType(typeAbsoluteOrdinal): Self.ordinal(descriptor)
            case DescType(typeFileURL), DescType(typeBookmarkData), DescType(typeAlias), DescType(typeFSRef): descriptor.fileURLValue.map(Self.file)
            case DescType(typeLongDateTime), DescType(typeISO8601DateTime), DescType(typeCFAbsoluteTime): descriptor.dateValue.map(Self.date)
            case _ where descriptor.isRecordDescriptor: Self.recordValue(of: descriptor, in: dictionary, depth: depth)
            default: nil
            }
        self =
            decoded
            ?? .opaque(
                type: descriptor.descriptorType, data: descriptor.data,
                value: descriptor.stringValue ?? descriptor.coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint)).map { real in "\(real.doubleValue)" })
    }

    private static func ordinal(_ descriptor: NSAppleEventDescriptor) -> Self? {
        Ordinal.allCases.first { ordinal in ordinal.traits.type == descriptor.descriptorType && ordinal.traits.code == descriptor.enumCodeValue }.map { ordinal in .text(ordinal.rawValue) }
    }

    private static func specifierValue(of descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary, depth: Int) -> Self? {
        let desired = descriptor.forKeyword(AEKeyword(keyAEDesiredClass)).map { desired in ScriptingDictionary.name(of: desired.typeCodeValue, in: [dictionary.types, dictionary.properties]) }
        let form = descriptor.forKeyword(AEKeyword(keyAEKeyForm)).flatMap { code in KeyForm.allCases.first { form in form.code == code.enumCodeValue } }
        return switch (desired, form, descriptor.forKeyword(AEKeyword(keyAEKeyData)), descriptor.forKeyword(AEKeyword(keyAEContainer))) {
        case (let desired?, .property?, let key?, let container?):
            .specifier(
                class: desired, form: .property,
                key: .type(ScriptingDictionary.name(of: key.typeCodeValue, in: dictionary.scope(container.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue ?? FourCharCode(cApplication)))),
                container: Self(container, in: dictionary, depth: depth + 1))
        case (let desired?, let form?, let key?, let container?):
            .specifier(class: desired, form: form, key: ordinal(key) ?? Self(key, in: dictionary, depth: depth + 1), container: Self(container, in: dictionary, depth: depth + 1))
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): recordValue(of: descriptor, in: dictionary, depth: depth)
        }
    }

    private static func exactNumber<Value: FixedWidthInteger & ConvertibleFromBytes>(_: Value.Type, from descriptor: NSAppleEventDescriptor) -> Self? {
        let data = descriptor.data
        return data.bytes.loadUnaligned(fromByteOffset: data.count == MemoryLayout<Value>.size ? 0 : nil, as: Value.self).flatMap { integer in Double(exactly: integer) }.map(Self.number)
    }

    private static func listValue(of descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary, depth: Int) -> Self? {
        let count = descriptor.numberOfItems
        let items = (1..<count + 1).compactMap(descriptor.atIndex)
        return items.count == count ? .list(items.map { item in Self(item, in: dictionary, depth: depth + 1) }) : nil
    }

    private static func recordValue(of descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary, depth: Int) -> Self? {
        let scope = dictionary.scope(descriptor.forKeyword(AEKeyword(pClass))?.typeCodeValue ?? descriptor.descriptorType)
        let user = descriptor.forKeyword(AEKeyword(keyASUserRecordFields))
        let labels = user?.numberOfItems ?? 0
        let labelled: [(String, Self)] = stride(from: 1, to: labels, by: 2).compactMap { index in
            (user?.atIndex(index)?.stringValue).flatMap { label in user?.atIndex(index + 1).map { value in (label, Self(value, in: dictionary, depth: depth + 1)) } }
        }
        let names = Set(labelled.map(\.0))
        let keywords = (1..<descriptor.numberOfItems + 1).map { index in (index, descriptor.keywordForDescriptor(at: index)) }.filter { $0.1 != AEKeyword(keyASUserRecordFields) }
        let keyed: [(String, Self)] = keywords.compactMap { index, keyword in
            let name = ScriptingDictionary.name(of: keyword, in: scope)
            return descriptor.atIndex(index).map { value in (names.contains(name) ? keyword.codeString : name, Self(value, in: dictionary, depth: depth + 1)) }
        }
        let fields = keyed + labelled
        let complete = labelled.count * 2 == labels && keyed.count == keywords.count && Set(fields.map(\.0)).count == fields.count
        return complete ? .record(type: descriptor.descriptorType, fields: Dictionary(uniqueKeysWithValues: fields)) : nil
    }

    // --- [ENCODING]

    func descriptor(as types: Set<ScriptingDictionary.TypeName> = [], in dictionary: ScriptingDictionary) throws(ApplicationError) -> NSAppleEventDescriptor {
        switch self {
        case .null: .null()
        case .bool(let value): NSAppleEventDescriptor(boolean: value)
        case .number(let value): try Self.numberDescriptor(value, whole: types.contains(.primitive(.integer))).get()
        case .text(let text) where types.isSubset(of: [.primitive(.text), .primitive(.any)]): NSAppleEventDescriptor(string: text)
        case .text(let text): try Self.textDescriptor(text, as: types, in: dictionary)
        case .list(let items): try NSAppleEventDescriptor.list(items.mapCollectingErrors { item throws(ApplicationError) in try item.descriptor(as: types, in: dictionary) })
        case .record(let type, let fields): try Self.recordDescriptor(type, fields, in: dictionary)
        case .type(let name): try NSAppleEventDescriptor(typeCode: ScriptingDictionary.resolve(name, in: [dictionary.types, dictionary.properties]).get().code)
        case .enumerator(let name): try NSAppleEventDescriptor(enumCode: ScriptingDictionary.resolve(name, in: [dictionary.enumerators(of: types), dictionary.enumerators]).get().code)
        case .date(let date): NSAppleEventDescriptor(date: date)
        case .file(let url): try Self.fileDescriptor(url, for: types).get()
        case .specifier(let desiredClass, let form, let key, let container): try Self.specifierDescriptor(desiredClass, form: form, key: key, container: container, in: dictionary)
        case .opaque(let type, let data, _): try Self.encoded(NSAppleEventDescriptor(descriptorType: type, data: data)).get()
        }
    }

    private static func encoded(_ descriptor: NSAppleEventDescriptor?) -> Result<NSAppleEventDescriptor, ApplicationError> { descriptor.map(Result.success) ?? .failure(.encodingFailed) }

    private static func numberDescriptor(_ value: Double, whole: Bool) -> Result<NSAppleEventDescriptor, ApplicationError> {
        switch whole ? (Int32(exactly: value), Int64(exactly: value)) : (nil, nil) {
        case (let short?, _): .success(NSAppleEventDescriptor(int32: short))
        case (nil, let long?): encoded(withUnsafeBytes(of: long) { bytes in unsafe NSAppleEventDescriptor(descriptorType: DescType(typeSInt64), data: Data(bytes)) })
        case (nil, nil): .success(NSAppleEventDescriptor(double: value))
        }
    }

    private static func textDescriptor(_ text: String, as types: Set<ScriptingDictionary.TypeName>, in dictionary: ScriptingDictionary) throws(ApplicationError) -> NSAppleEventDescriptor {
        let enumerators = dictionary.enumerators(of: types)
        let file =
            types.isDisjoint(with: [.primitive(.file), .primitive(.alias), .primitive(.fileSpecification)])
            ? nil : URL(string: text).flatMap { url in url.isFileURL ? url : nil } ?? (text.hasPrefix("/") ? URL(filePath: text) : nil)
        let candidates: [Result<NSAppleEventDescriptor, ApplicationError>?] = [
            enumerators.matches(text) != nil ? ScriptingDictionary.resolve(text, in: [enumerators]).map { term in NSAppleEventDescriptor(enumCode: term.code) } : nil,
            types.contains(.primitive(.type)) ? ScriptingDictionary.resolve(text, in: [dictionary.types, dictionary.properties]).map { term in NSAppleEventDescriptor(typeCode: term.code) } : nil,
            types.contains(.primitive(.date)) ? Result { try Date(text, strategy: .iso8601) }.mapError { error in ApplicationError(error) }.map(NSAppleEventDescriptor.init(date:)) : nil,
            file.map { url in fileDescriptor(url, for: types) }
        ]
        let readings = candidates.compactMap(\.self)
        let refusal = types.isDisjoint(with: [.primitive(.text), .primitive(.any)]) ? ApplicationError(readings.map { reading in reading[case: \.failure] }) : nil
        return switch (readings.firstNonNil { reading in reading[case: \.success] }, refusal) {
        case (let descriptor?, _): descriptor
        case (nil, let refusal?): throw refusal
        case (nil, nil): NSAppleEventDescriptor(string: text)
        }
    }

    private static func fileDescriptor(_ url: URL, for types: Set<ScriptingDictionary.TypeName>) -> Result<NSAppleEventDescriptor, ApplicationError> {
        types.contains(.primitive(.alias))
            ? Result { try url.bookmarkData() }.mapError { error in ApplicationError(error) }.flatMap { bookmark in
                encoded(NSAppleEventDescriptor(descriptorType: DescType(typeBookmarkData), data: bookmark)?.coerce(toDescriptorType: DescType(typeAlias)))
            } : .success(NSAppleEventDescriptor(fileURL: url))
    }

    private static func recordDescriptor(_ type: DescType, _ fields: [String: Self], in dictionary: ScriptingDictionary) throws(ApplicationError) -> NSAppleEventDescriptor {
        let sorted = fields.sorted { left, right in left.key < right.key }
        let classed = sorted.first { label, _ in ScriptingDictionary.resolve(label, in: [dictionary.properties])[case: \.success]?.code == FourCharCode(pClass) }?.value
        let scopes = dictionary.scope(classed.flatMap(dictionary.classCode(of:)) ?? type)
        let entries = try sorted.mapCollectingErrors { label, value throws(ApplicationError) in
            let term: ScriptingDictionary.Term? =
                switch ScriptingDictionary.resolve(label, in: scopes) {
                case .success(let term): term
                case .failure(.unmatched(let miss)) where miss.reason == .missing: nil
                case .failure(let error): throw error
                }
            return (keyword: term?.code, label: label, descriptor: try value.descriptor(as: term?.types ?? [], in: dictionary))
        }
        let keyed: [(AEKeyword, NSAppleEventDescriptor)] = entries.compactMap { entry in entry.keyword.map { keyword in (keyword, entry.descriptor) } }
        let user: [NSAppleEventDescriptor] = entries.lazy.filter { $0.keyword == nil }.flatMap { [NSAppleEventDescriptor(string: $0.label), $0.descriptor] }
        let record = user.isEmpty ? keyed : keyed + [(AEKeyword(keyASUserRecordFields), NSAppleEventDescriptor.list(user))]
        return try encoded(NSAppleEventDescriptor.record(record.requiringUniqueKeywords(), as: type)).get()
    }

    private static func specifierDescriptor(_ desiredClass: String, form: KeyForm, key: Self, container: Self, in dictionary: ScriptingDictionary) throws(ApplicationError) -> NSAppleEventDescriptor {
        let containerClass = dictionary.classCode(of: container)
        let ordinals = Ordinal.allCases.filter { ordinal in ordinal.traits.form == form }
        let desired: Result<FourCharCode, ApplicationError> =
            switch form {
            case .property: .success(FourCharCode(cProperty))
            case .index, .name, .id, .relative, .range, .test, .whose: ScriptingDictionary.resolve(desiredClass, in: dictionary.classes(in: containerClass)).map(\.code)
            }
        let named: Result<NSAppleEventDescriptor, ApplicationError>? =
            switch form {
            case .property: (key.text ?? key.type).map { name in ScriptingDictionary.resolve(name, in: dictionary.scope(containerClass)).map { term in NSAppleEventDescriptor(typeCode: term.code) } }
            case .index, .relative:
                key.text.map { text in
                    let matched = SearchError.single(
                        ordinals.filter { ordinal in ordinal.rawValue == text }, subject: "ordinal (\(form.rawValue))", query: text, candidates: ordinals.map(\.rawValue), named: \.rawValue)
                    return matched.mapError(ApplicationError.unmatched).flatMap { ordinal in encoded(ordinal.key) }
                } ?? key.number.map { value in encoded(Int32(exactly: value).map(NSAppleEventDescriptor.init(int32:))) }
            case .name, .id, .range, .test, .whose: nil
            }
        let (resolved, keyData, containerData) = try ApplicationError.combine(
            desired, named ?? Result { () throws(ApplicationError) in try key.descriptor(as: [.primitive(.integer)], in: dictionary) },
            Result { () throws(ApplicationError) in try container.descriptor(in: dictionary) })
        return try encoded(NSAppleEventDescriptor.specifier(resolved, form: form, key: keyData, in: containerData)).get()
    }
}
