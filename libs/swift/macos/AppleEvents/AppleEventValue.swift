internal import Carbon.OpenScripting
internal import CasePathsCore
public import CoreServices.AE
internal import Encoding
internal import Errors
public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public enum AppleEventValue: Sendable {
    public enum KeyForm: String, CaseIterable, Codable, Sendable {
        case property, index, name, id, relative, range, test, whose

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

    public enum Ordinal: String, CaseIterable, Sendable {
        case first, middle, last, any, every, next, previous

        var traits: (form: KeyForm, code: FourCharCode) {
            switch self {
            case .first: (.index, FourCharCode(kAEFirst))
            case .middle: (.index, FourCharCode(kAEMiddle))
            case .last: (.index, FourCharCode(kAELast))
            case .any: (.index, FourCharCode(kAEAny))
            case .every: (.index, FourCharCode(kAEAll))
            case .next: (.relative, FourCharCode(kAENext))
            case .previous: (.relative, FourCharCode(kAEPrevious))
            }
        }

        var type: DescType { traits.form == .relative ? DescType(typeEnumerated) : DescType(typeAbsoluteOrdinal) }

        var key: NSAppleEventDescriptor? { NSAppleEventDescriptor(descriptorType: type, data: NSAppleEventDescriptor(enumCode: traits.code).data) }

        public func specifier(_ desired: DescType, in container: NSAppleEventDescriptor = .null()) -> NSAppleEventDescriptor? {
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
    private enum Tag: String, Codable { case record, type, enumerator, date, file, specifier, opaque }

    private enum Key: String, CodingKey {
        case tag = "_tag"
        case fields, name, date, url, `class`, form, key, container, type, data, value
    }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        let primitive: Self? =
            try value.decodeNil()
            ? .null
            : value.decodeIfMatching(Bool.self).map(Self.bool) ?? value.decodeIfMatching(Double.self).map(Self.number) ?? value.decodeIfMatching(String.self).map(Self.text)
                ?? value.decodeIfMatching([Self].self).map(Self.list)
        self = try primitive ?? Self(tagged: decoder.container(keyedBy: Key.self), untagged: value)
    }

    private init(tagged fields: KeyedDecodingContainer<Key>, untagged value: any SingleValueDecodingContainer) throws {
        self =
            switch try fields.decodeIfPresent(Tag.self, forKey: .tag) {
            case .none: try .record(type: DescType(typeAERecord), fields: value.decode([String: Self].self))
            case .record: try .record(type: Self.code(in: fields), fields: fields.decode([String: Self].self, forKey: .fields))
            case .type: try .type(fields.decode(String.self, forKey: .name))
            case .enumerator: try .enumerator(fields.decode(String.self, forKey: .name))
            case .date: try .date(Date(iso8601: fields.decode(String.self, forKey: .date)))
            case .file: try .file(fields.decode(URL.self, forKey: .url))
            case .specifier:
                try .specifier(
                    class: fields.decode(String.self, forKey: .class), form: fields.decode(KeyForm.self, forKey: .form), key: fields.decode(Self.self, forKey: .key),
                    container: fields.decodeIfPresent(Self.self, forKey: .container) ?? .null)
            case .opaque: try .opaque(type: Self.code(in: fields), data: fields.decode(Data.self, forKey: .data), value: fields.decodeIfPresent(String.self, forKey: .value))
            }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .null: try Never?.none.encode(to: encoder)
        case .bool(let value): try value.encode(to: encoder)
        case .number(let value): try value.encode(to: encoder)
        case .text(let value): try value.encode(to: encoder)
        case .list(let items): try items.encode(to: encoder)
        case .record(DescType(typeAERecord), let entries): try entries.encode(to: encoder)
        case .record(let type, let entries): try Self.tagged(.record, [.type: type.codeString, .fields: entries], to: encoder)
        case .type(let name): try Self.tagged(.type, [.name: name], to: encoder)
        case .enumerator(let name): try Self.tagged(.enumerator, [.name: name], to: encoder)
        case .date(let date): try Self.tagged(.date, [.date: date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))], to: encoder)
        case .file(let url): try Self.tagged(.file, [.url: url], to: encoder)
        case .specifier(let desiredClass, let form, let key, let container): try Self.tagged(.specifier, [.class: desiredClass, .form: form, .key: key, .container: container], to: encoder)
        case .opaque(let type, let data, let value): try Self.tagged(.opaque, [.type: type.codeString, .data: data, .value: value], to: encoder)
        }
    }

    private static func code(in fields: KeyedDecodingContainer<Key>) throws -> DescType {
        let text = try fields.decode(String.self, forKey: .type)
        return switch DescType(codeString: text) {
        case let code?: code
        case nil: throw DecodingError.dataCorruptedError(forKey: .type, in: fields, debugDescription: "invalid four-character code: \(text)")
        }
    }

    private static func tagged(_ tag: Tag, _ fields: KeyValuePairs<Key, (any Encodable)?>, to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(tag, forKey: .tag)
        try fields.forEach { key, value in try value.map { value in try container.encode(value, forKey: key) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AppleEventValue {
    init(_ descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary) {
        let decoded: Self? =
            switch descriptor.descriptorType {
            case DescType(typeObjectSpecifier):
                switch (
                    descriptor.forKeyword(AEKeyword(keyAEDesiredClass)),
                    descriptor.forKeyword(AEKeyword(keyAEKeyForm)).flatMap { code in KeyForm.allCases.first { form in form.code == code.enumCodeValue } },
                    descriptor.forKeyword(AEKeyword(keyAEKeyData)), descriptor.forKeyword(AEKeyword(keyAEContainer))
                ) {
                case let (desired?, form?, key?, container?):
                    .specifier(
                        class: ScriptingDictionary.name(of: desired.typeCodeValue, in: [dictionary.types, dictionary.properties]), form: form,
                        key: form == .property
                            ? .type(
                                ScriptingDictionary.name(of: key.typeCodeValue, in: dictionary.scope(container.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue ?? FourCharCode(cApplication))))
                            : Self.ordinal(key) ?? Self(key, in: dictionary), container: Self(container, in: dictionary))
                case (_, _, _, _): Self.recordValue(of: descriptor, in: dictionary)
                }
            case DescType(typeNull): .null
            case DescType(typeType) where descriptor.typeCodeValue == FourCharCode(cMissingValue): .null
            case DescType(typeTrue), DescType(typeFalse), DescType(typeBoolean): .bool(descriptor.booleanValue)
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
        Ordinal.allCases.first { ordinal in ordinal.type == descriptor.descriptorType && ordinal.traits.code == descriptor.enumCodeValue }.map { ordinal in .text(ordinal.rawValue) }
    }

    private static func exactNumber<Value: FixedWidthInteger & ConvertibleFromBytes>(_: Value.Type, from descriptor: NSAppleEventDescriptor) -> Self? {
        let data = descriptor.data
        return data.bytes.loadUnaligned(fromByteOffset: data.count == MemoryLayout<Value>.size ? 0 : nil, as: Value.self).flatMap { integer in Double(exactly: integer) }.map(Self.number)
    }

    private static func recordValue(of descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary) -> Self {
        let scope = dictionary.scope(descriptor.forKeyword(AEKeyword(pClass))?.typeCodeValue ?? descriptor.descriptorType)
        let user = descriptor.forKeyword(AEKeyword(keyASUserRecordFields))
        let keyed: [(String, Self)] = (1..<descriptor.numberOfItems + 1).compactMap { index in
            let keyword = descriptor.keywordForDescriptor(at: index)
            return keyword == AEKeyword(keyASUserRecordFields) ? nil : descriptor.atIndex(index).map { value in (ScriptingDictionary.name(of: keyword, in: scope), Self(value, in: dictionary)) }
        }
        let labelled: [(String, Self)] = stride(from: 1, to: user?.numberOfItems ?? 0, by: 2).compactMap { index in
            switch (user?.atIndex(index)?.stringValue, user?.atIndex(index + 1)) {
            case let (label?, value?): (label, Self(value, in: dictionary))
            case (_, _): nil
            }
        }
        return .record(type: descriptor.descriptorType, fields: Dictionary(keyed + labelled) { first, _ in first })
    }

    func descriptor(as types: Set<ScriptingDictionary.TypeName>, in dictionary: ScriptingDictionary) throws(AggregateError<DomainError<AppleEventReason>>) -> NSAppleEventDescriptor {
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
        case .file(let url): try Self.fileDescriptor(url, for: types)
        case .specifier(let desiredClass, let form, let key, let container): try Self.specifierDescriptor(desiredClass, form: form, key: key, container: container, in: dictionary)
        case .opaque(let type, let data, _): try Self.encoded(NSAppleEventDescriptor(descriptorType: type, data: data), as: type.codeString).get()
        }
    }

    private func descriptorResult(in dictionary: ScriptingDictionary, as types: Set<ScriptingDictionary.TypeName> = []) -> Result<NSAppleEventDescriptor, AggregateError<DomainError<AppleEventReason>>>
    { Result { () throws(AggregateError<DomainError<AppleEventReason>>) in try descriptor(as: types, in: dictionary) } }

    private static func encoded(_ descriptor: NSAppleEventDescriptor?, as subject: @autoclosure () -> String) -> Result<NSAppleEventDescriptor, AggregateError<DomainError<AppleEventReason>>> {
        descriptor.map(Result.success) ?? .failure(AggregateError(first: DomainError<AppleEventReason>(subject: subject(), reason: .encodingFailed)))
    }

    private static func textDescriptor(
        _ text: String, as types: Set<ScriptingDictionary.TypeName>, in dictionary: ScriptingDictionary
    ) throws(AggregateError<DomainError<AppleEventReason>>) -> NSAppleEventDescriptor {
        let enumerators = dictionary.enumerators(of: types)
        let named = types.contains(.primitive(.type)) ? ScriptingDictionary.resolve(text, in: [dictionary.types, dictionary.properties]) : nil
        let dated = types.contains(.primitive(.date)) ? Result { try Date(iso8601: text) }.mapError { error in AggregateError(first: DomainError<AppleEventReason>(subject: text, error)) } : nil
        let file =
            types.isDisjoint(with: [.primitive(.file), .primitive(.alias), .primitive(.fileSpecification)])
            ? nil : URL(string: text).flatMap { url in url.isFileURL ? url : nil } ?? (text.hasPrefix("/") ? URL(filePath: text) : nil)
        return switch (enumerators.contains(text), named, dated, file, types.isDisjoint(with: [.primitive(.text), .primitive(.any)])) {
        case (true, _, _, _, _): try NSAppleEventDescriptor(enumCode: ScriptingDictionary.resolve(text, in: [enumerators]).get().code)
        case (false, .success(let term), _, _, _): NSAppleEventDescriptor(typeCode: term.code)
        case (false, .failure(let failure), _, _, true): throw failure
        case (false, _, .success(let date), _, _): NSAppleEventDescriptor(date: date)
        case (false, _, .failure(let failure), _, true): throw failure
        case (false, _, _, let url?, _): try fileDescriptor(url, for: types)
        case (false, _, _, nil, _): NSAppleEventDescriptor(string: text)
        }
    }

    private static func fileDescriptor(_ url: URL, for types: Set<ScriptingDictionary.TypeName>) throws(AggregateError<DomainError<AppleEventReason>>) -> NSAppleEventDescriptor {
        let path = url.path(percentEncoded: false)
        return try types.contains(.primitive(.alias))
            ? Result { try url.bookmarkData() }.mapError { error in AggregateError(first: DomainError<AppleEventReason>(subject: path, error)) }.flatMap { bookmark in
                encoded(NSAppleEventDescriptor(descriptorType: DescType(typeBookmarkData), data: bookmark)?.coerce(toDescriptorType: DescType(typeAlias)), as: "alias \(path)")
            }.get() : NSAppleEventDescriptor(fileURL: url)
    }

    private static func recordDescriptor(_ type: DescType, _ fields: [String: Self], in dictionary: ScriptingDictionary) throws(AggregateError<DomainError<AppleEventReason>>) -> NSAppleEventDescriptor
    {
        let sorted = fields.sorted { left, right in left.key < right.key }
        let classed = sorted.first { label, _ in ScriptingDictionary.resolve(label, in: [dictionary.properties])[case: \.success]?.code == FourCharCode(pClass) }?.value
        let scopes = dictionary.scope(classed.flatMap(dictionary.classCode(of:)) ?? type)
        let entries = try AggregateError.traverse(sorted) { label, value in
            let term = ScriptingDictionary.resolve(label, in: scopes)[case: \.success]
            return value.descriptorResult(in: dictionary, as: term?.types ?? []).map { descriptor in (keyword: term?.code, label: label, descriptor: descriptor) }
        }.get()
        let keyed: [(AEKeyword, NSAppleEventDescriptor)] = entries.compactMap { entry in entry.keyword.map { keyword in (keyword, entry.descriptor) } }
        let user: [NSAppleEventDescriptor] = entries.flatMap { entry in entry.keyword == nil ? [NSAppleEventDescriptor(string: entry.label), entry.descriptor] : [] }
        return try encoded(
            NSAppleEventDescriptor.record(user.isEmpty ? keyed : keyed + [(AEKeyword(keyASUserRecordFields), NSAppleEventDescriptor.list(user))], as: type),
            as: "record \(ScriptingDictionary.name(of: type, in: [dictionary.types]))"
        ).get()
    }

    private static func specifierDescriptor(
        _ desiredClass: String, form: KeyForm, key: Self, container: Self, in dictionary: ScriptingDictionary
    ) throws(AggregateError<DomainError<AppleEventReason>>) -> NSAppleEventDescriptor {
        let containerClass = dictionary.classCode(of: container)
        let ordinals = Ordinal.allCases.filter { ordinal in ordinal.traits.form == form }
        let desired: Result<FourCharCode, AggregateError<DomainError<AppleEventReason>>> =
            form == .property ? .success(FourCharCode(cProperty)) : ScriptingDictionary.resolve(desiredClass, in: dictionary.classes(in: containerClass)).map(\.code)
        let data: Result<NSAppleEventDescriptor, AggregateError<DomainError<AppleEventReason>>> =
            switch (form, key) {
            case (.property, .text(let name)), (.property, .type(let name)):
                ScriptingDictionary.resolve(name, in: dictionary.scope(containerClass)).map { term in NSAppleEventDescriptor(typeCode: term.code) }
            case (.index, .text(let text)), (.relative, .text(let text)):
                AggregateError.lift(
                    SearchError.single(
                        ordinals.filter { ordinal in ordinal.rawValue == text }, subject: "ordinal (\(form.rawValue))", query: text, candidates: ordinals.map(\.rawValue), named: \.rawValue)
                ) { miss in DomainError<AppleEventReason>(subject: text, reason: .unmatched(miss)) }.flatMap { ordinal in encoded(ordinal.key, as: "ordinal \(text)") }
            case (.index, .number(let value)): encoded(Int32(exactly: value).map(NSAppleEventDescriptor.init(int32:)), as: "index \(value)")
            case (_, _): key.descriptorResult(in: dictionary, as: [.primitive(.integer)])
            }
        let (resolved, keyData, containerData) = try AggregateError.combine(desired, data, container.descriptorResult(in: dictionary)).get()
        return try encoded(NSAppleEventDescriptor.specifier(resolved, form: form, key: keyData, in: containerData), as: "specifier \(desiredClass)").get()
    }
}
