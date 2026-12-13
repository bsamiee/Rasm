internal import Algorithms
internal import Carbon.OpenScripting
public import CasePaths
internal import CasePathsCore
public import CoreServices.AE
internal import Encoding
public import Foundation
internal import Search

// --- [MODELS] --------------------------------------------------------------------------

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

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let value = try decoder.singleValueContainer()
            let primitive: Self? =
                try value.decodeNil()
                ? .null
                : value.decodeIfMatching(Bool.self).map(Self.bool) ?? value.decodeIfMatching(Double.self).map(Self.number) ?? value.decodeIfMatching(String.self).map(Self.text)
                    ?? value.decodeIfMatching([Self].self).map(Self.list)
            return try primitive ?? Self(tagged: decoder.container(keyedBy: Key.self), untagged: value)
        }
    }

    private init(tagged fields: KeyedDecodingContainer<Key>, untagged value: any SingleValueDecodingContainer) throws(DecodingError) {
        let tag = try fields.decodeField(forKey: .tag, as: Tag?.self)
        self = try DecodingError.converting(at: fields.codingPath) {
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
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        switch self {
        case .null: try EncodingError.converting(self, at: encoder.codingPath) { try Never?.none.encode(to: encoder) }
        case .bool(let value): try EncodingError.converting(self, at: encoder.codingPath) { try value.encode(to: encoder) }
        case .number(let value): try EncodingError.converting(self, at: encoder.codingPath) { try value.encode(to: encoder) }
        case .text(let value): try EncodingError.converting(self, at: encoder.codingPath) { try value.encode(to: encoder) }
        case .list(let items): try EncodingError.converting(self, at: encoder.codingPath) { try items.encode(to: encoder) }
        case .record(DescType(typeAERecord), let entries) where entries[Key.tag.rawValue] == nil: try EncodingError.converting(self, at: encoder.codingPath) { try entries.encode(to: encoder) }
        case .record(let type, let entries): try Self.tagged(.record, [.type: type.codeString, .fields: entries], to: encoder)
        case .type(let name): try Self.tagged(.type, [.name: name], to: encoder)
        case .enumerator(let name): try Self.tagged(.enumerator, [.name: name], to: encoder)
        case .date(let date): try Self.tagged(.date, [.date: date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))], to: encoder)
        case .file(let url): try Self.tagged(.file, [.url: url], to: encoder)
        case .specifier(let desiredClass, let form, let key, let container): try Self.tagged(.specifier, [.class: desiredClass, .form: form, .key: key, .container: container], to: encoder)
        case .opaque(let type, let data, let value): try Self.tagged(.opaque, [.type: type.codeString, .data: data, .value: value], to: encoder)
        }
    }

    private static func code(in fields: KeyedDecodingContainer<Key>) throws(DecodingError) -> DescType {
        let text = try fields.decodeField(forKey: .type, as: String.self)
        return switch DescType(codeString: text) {
        case let code?: code
        case nil: throw DecodingError.dataCorruptedError(forKey: .type, in: fields, debugDescription: "invalid four-character code: \(text)")
        }
    }

    private static func tagged(_ tag: Tag, _ fields: KeyValuePairs<Key, (any Encodable)?>, to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(tag, at: encoder.codingPath) { () throws(any Error) in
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AppleEventValue {
    init(_ descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary) {
        let decoded: Self? =
            switch descriptor.descriptorType {
            case DescType(typeObjectSpecifier): Self.specifierValue(of: descriptor, in: dictionary)
            case DescType(typeNull): .null
            case DescType(typeType) where descriptor.typeCodeValue == FourCharCode(cMissingValue): .null
            case DescType(typeTrue): .bool(true)
            case DescType(typeFalse): .bool(false)
            case DescType(typeBoolean): .bool(descriptor.booleanValue)
            case DescType(typeSInt64): Self.exactNumber(Int64.self, from: descriptor)
            case DescType(typeUInt64): Self.exactNumber(UInt64.self, from: descriptor)
            case DescType(typeSInt16), DescType(typeUInt16), DescType(typeSInt32), DescType(typeUInt32), DescType(typeIEEE32BitFloatingPoint), DescType(typeIEEE64BitFloatingPoint),
                DescType(type128BitFloatingPoint), DescType(typeDecimalStruct), DescType(typeFixed), DescType(typeLongFixed):
                descriptor.coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint)).flatMap { real in real.doubleValue.isFinite ? Self.number(real.doubleValue) : nil }
            case DescType(typeChar), DescType(typeCString), DescType(typePString), DescType(typeUnicodeText), DescType(typeUTF8Text), DescType(typeUTF16ExternalRepresentation),
                DescType(typeStyledText), DescType(typeIntlText):
                descriptor.stringValue.map(Self.text)
            case DescType(typeAEList): .list((1..<descriptor.numberOfItems + 1).compactMap(descriptor.atIndex).map { item in Self(item, in: dictionary) })
            case DescType(typeType), DescType(typeKeyword): .type(ScriptingDictionary.name(of: descriptor.typeCodeValue, in: [dictionary.types, dictionary.properties]))
            case DescType(typeEnumerated): .enumerator(ScriptingDictionary.name(of: descriptor.enumCodeValue, in: [dictionary.enumerators]))
            case DescType(typeAbsoluteOrdinal): Self.ordinal(descriptor)
            case DescType(typeFileURL), DescType(typeBookmarkData), DescType(typeAlias), DescType(typeFSRef): descriptor.fileURLValue.map(Self.file)
            case DescType(typeLongDateTime), DescType(typeISO8601DateTime), DescType(typeCFAbsoluteTime): descriptor.dateValue.map(Self.date)
            case _ where descriptor.isRecordDescriptor: Self.recordValue(of: descriptor, in: dictionary)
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

    private static func specifierValue(of descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary) -> Self {
        let desired = descriptor.forKeyword(AEKeyword(keyAEDesiredClass)).map { desired in ScriptingDictionary.name(of: desired.typeCodeValue, in: [dictionary.types, dictionary.properties]) }
        let form = descriptor.forKeyword(AEKeyword(keyAEKeyForm)).flatMap { code in KeyForm.allCases.first { form in form.code == code.enumCodeValue } }
        return switch (desired, form, descriptor.forKeyword(AEKeyword(keyAEKeyData)), descriptor.forKeyword(AEKeyword(keyAEContainer))) {
        case (let desired?, .property?, let key?, let container?):
            .specifier(
                class: desired, form: .property,
                key: .type(ScriptingDictionary.name(of: key.typeCodeValue, in: dictionary.scope(container.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue ?? FourCharCode(cApplication)))),
                container: Self(container, in: dictionary))
        case (let desired?, let form?, let key?, let container?): .specifier(class: desired, form: form, key: ordinal(key) ?? Self(key, in: dictionary), container: Self(container, in: dictionary))
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): recordValue(of: descriptor, in: dictionary)
        }
    }

    private static func exactNumber<Value: FixedWidthInteger & ConvertibleFromBytes>(_: Value.Type, from descriptor: NSAppleEventDescriptor) -> Self? {
        let data = descriptor.data
        return data.bytes.loadUnaligned(fromByteOffset: data.count == MemoryLayout<Value>.size ? 0 : nil, as: Value.self).flatMap { integer in Double(exactly: integer) }.map(Self.number)
    }

    private static func recordValue(of descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary) -> Self {
        let scope = dictionary.scope(descriptor.forKeyword(AEKeyword(pClass))?.typeCodeValue ?? descriptor.descriptorType)
        let user = descriptor.forKeyword(AEKeyword(keyASUserRecordFields))
        let keyed: [(String, Self)] = (1..<descriptor.numberOfItems + 1).filter { index in descriptor.keywordForDescriptor(at: index) != AEKeyword(keyASUserRecordFields) }.compactMap { index in
            descriptor.atIndex(index).map { value in (ScriptingDictionary.name(of: descriptor.keywordForDescriptor(at: index), in: scope), Self(value, in: dictionary)) }
        }
        let labelled: [(String, Self)] = stride(from: 1, to: user?.numberOfItems ?? 0, by: 2).compactMap { index in
            (user?.atIndex(index)?.stringValue).flatMap { label in user?.atIndex(index + 1).map { value in (label, Self(value, in: dictionary)) } }
        }
        return .record(type: descriptor.descriptorType, fields: Dictionary(keyed + labelled) { first, _ in first })
    }

    func descriptor(as types: Set<ScriptingDictionary.TypeName>, in dictionary: ScriptingDictionary) throws(AggregateError<ApplicationError>) -> NSAppleEventDescriptor {
        switch self {
        case .null: .null()
        case .bool(let value): NSAppleEventDescriptor(boolean: value)
        case .number(let value): (types.contains(.primitive(.integer)) ? Int32(exactly: value) : nil).map(NSAppleEventDescriptor.init(int32:)) ?? NSAppleEventDescriptor(double: value)
        case .text(let text): try Self.textDescriptor(text, as: types, in: dictionary)
        case .list(let items): try NSAppleEventDescriptor.list(AggregateError.traverse(items) { item in item.descriptorResult(in: dictionary, as: types) }.get())
        case .record(let type, let fields): try Self.recordDescriptor(type, fields, in: dictionary)
        case .type(let name): try NSAppleEventDescriptor(typeCode: ScriptingDictionary.resolve(name, in: [dictionary.types, dictionary.properties]).get().code)
        case .enumerator(let name): try NSAppleEventDescriptor(enumCode: ScriptingDictionary.resolve(name, in: [dictionary.enumerators(of: types), dictionary.enumerators]).get().code)
        case .date(let date): NSAppleEventDescriptor(date: date)
        case .file(let url): try Self.fileDescriptor(url, for: types).get()
        case .specifier(let desiredClass, let form, let key, let container): try Self.specifierDescriptor(desiredClass, form: form, key: key, container: container, in: dictionary)
        case .opaque(let type, let data, _): try Self.encoded(NSAppleEventDescriptor(descriptorType: type, data: data)).get()
        }
    }

    private func descriptorResult(in dictionary: ScriptingDictionary, as types: Set<ScriptingDictionary.TypeName> = []) -> Result<NSAppleEventDescriptor, AggregateError<ApplicationError>> {
        Result { () throws(AggregateError<ApplicationError>) in try descriptor(as: types, in: dictionary) }
    }

    private static func encoded(_ descriptor: NSAppleEventDescriptor?) -> Result<NSAppleEventDescriptor, AggregateError<ApplicationError>> {
        descriptor.map(Result.success) ?? .failure(AggregateError(first: ApplicationError(.encodingFailed)))
    }

    private static func textDescriptor(
        _ text: String, as types: Set<ScriptingDictionary.TypeName>, in dictionary: ScriptingDictionary
    ) throws(AggregateError<ApplicationError>) -> NSAppleEventDescriptor {
        let enumerators = dictionary.enumerators(of: types)
        let file = URL(string: text).flatMap { url in url.isFileURL ? url : nil } ?? (text.hasPrefix("/") ? URL(filePath: text) : nil)
        let candidates: [Result<NSAppleEventDescriptor, AggregateError<ApplicationError>>?] = [
            enumerators.contains(text) ? ScriptingDictionary.resolve(text, in: [enumerators]).map { term in NSAppleEventDescriptor(enumCode: term.code) } : nil,
            types.contains(.primitive(.type)) ? ScriptingDictionary.resolve(text, in: [dictionary.types, dictionary.properties]).map { term in NSAppleEventDescriptor(typeCode: term.code) } : nil,
            types.contains(.primitive(.date))
                ? Result { try Date(text, strategy: .iso8601) }.mapError { error in AggregateError(first: ApplicationError(error)) }.map(NSAppleEventDescriptor.init(date:)) : nil,
            types.isDisjoint(with: [.primitive(.file), .primitive(.alias), .primitive(.fileSpecification)]) ? nil : file.map { url in fileDescriptor(url, for: types) }
        ]
        let readings = candidates.compactMap(\.self)
        let refusal = types.isDisjoint(with: [.primitive(.text), .primitive(.any)]) ? AggregateError(readings.compactMap { reading in reading[case: \.failure] }.flatMap(\.errors)) : nil
        return switch (readings.firstNonNil { reading in reading[case: \.success] }, refusal) {
        case (let descriptor?, _): descriptor
        case (nil, let refusal?): throw refusal
        case (nil, nil): NSAppleEventDescriptor(string: text)
        }
    }

    private static func fileDescriptor(_ url: URL, for types: Set<ScriptingDictionary.TypeName>) -> Result<NSAppleEventDescriptor, AggregateError<ApplicationError>> {
        types.contains(.primitive(.alias))
            ? Result { try url.bookmarkData() }.mapError { error in AggregateError(first: ApplicationError(error)) }.flatMap { bookmark in
                encoded(NSAppleEventDescriptor(descriptorType: DescType(typeBookmarkData), data: bookmark)?.coerce(toDescriptorType: DescType(typeAlias)))
            } : .success(NSAppleEventDescriptor(fileURL: url))
    }

    private static func recordDescriptor(_ type: DescType, _ fields: [String: Self], in dictionary: ScriptingDictionary) throws(AggregateError<ApplicationError>) -> NSAppleEventDescriptor {
        let sorted = fields.sorted { left, right in left.key < right.key }
        let classed = sorted.first { label, _ in ScriptingDictionary.resolve(label, in: [dictionary.properties])[case: \.success]?.code == FourCharCode(pClass) }?.value
        let scopes = dictionary.scope(classed.flatMap(dictionary.classCode(of:)) ?? type)
        let entries = try AggregateError.traverse(sorted) { label, value in
            let resolved = ScriptingDictionary.resolve(label, in: scopes)
            let term: Result<ScriptingDictionary.Term?, AggregateError<ApplicationError>> =
                switch resolved {
                case .success(let term): .success(term)
                case .failure(let error) where error.first.reason[case: \.unmatched]?.reason == .missing: .success(nil)
                case .failure(let error): .failure(error)
                }
            return term.flatMap { term in value.descriptorResult(in: dictionary, as: term?.types ?? []).map { descriptor in (keyword: term?.code, label: label, descriptor: descriptor) } }
        }.get()
        let keyed: [(AEKeyword, NSAppleEventDescriptor)] = entries.compactMap { entry in entry.keyword.map { keyword in (keyword, entry.descriptor) } }
        let collisions = Dictionary(grouping: entries.compactMap { entry in entry.keyword.map { keyword in (keyword, entry.label) } }, by: \.0).values.filter { labels in labels.count > 1 }.map {
            labels in labels.map(\.1).joined(separator: ", ")
        }.sorted()
        let user: [NSAppleEventDescriptor] = entries.filter { entry in entry.keyword == nil }.flatMap { entry in [NSAppleEventDescriptor(string: entry.label), entry.descriptor] }
        return switch collisions.first {
        case nil: try encoded(NSAppleEventDescriptor.record(keyed + (user.isEmpty ? [] : [(AEKeyword(keyASUserRecordFields), NSAppleEventDescriptor.list(user))]), as: type)).get()
        case .some: throw AggregateError(first: ApplicationError(.encodingFailed))
        }
    }

    private static func specifierDescriptor(
        _ desiredClass: String, form: KeyForm, key: Self, container: Self, in dictionary: ScriptingDictionary
    ) throws(AggregateError<ApplicationError>) -> NSAppleEventDescriptor {
        let containerClass = dictionary.classCode(of: container)
        let ordinals = Ordinal.allCases.filter { ordinal in ordinal.traits.form == form }
        let desired: Result<FourCharCode, AggregateError<ApplicationError>> =
            switch form {
            case .property: .success(FourCharCode(cProperty))
            case .index, .name, .id, .relative, .range, .test, .whose: ScriptingDictionary.resolve(desiredClass, in: dictionary.classes(in: containerClass)).map(\.code)
            }
        let named: Result<NSAppleEventDescriptor, AggregateError<ApplicationError>>? =
            switch form {
            case .property: (key.text ?? key.type).map { name in ScriptingDictionary.resolve(name, in: dictionary.scope(containerClass)).map { term in NSAppleEventDescriptor(typeCode: term.code) } }
            case .index, .relative:
                key.text.map { text in
                    let matched = SearchError.single(
                        ordinals.filter { ordinal in ordinal.rawValue == text }, subject: "ordinal (\(form.rawValue))", query: text, candidates: ordinals.map(\.rawValue), named: \.rawValue)
                    return AggregateError.lift(matched) { miss in ApplicationError(.unmatched(miss)) }.flatMap { ordinal in encoded(ordinal.key) }
                } ?? key.number.map { value in encoded(Int32(exactly: value).map(NSAppleEventDescriptor.init(int32:))) }
            case .name, .id, .range, .test, .whose: nil
            }
        let (resolved, keyData, containerData) = try AggregateError.combine(
            desired, named ?? key.descriptorResult(in: dictionary, as: [.primitive(.integer)]), container.descriptorResult(in: dictionary)
        ).get()
        return try encoded(NSAppleEventDescriptor.specifier(resolved, form: form, key: keyData, in: containerData)).get()
    }
}
