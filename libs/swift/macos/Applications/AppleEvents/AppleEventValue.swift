internal import Algorithms
internal import Carbon.OpenScripting
public import CasePaths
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

        var key: NSAppleEventDescriptor? { NSAppleEventDescriptor.scalar(traits.code, as: traits.type) }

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
    public init(integerLiteral value: Int) { self.init(Int64(value), as: DescType(typeSInt64)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(arrayLiteral elements: Self...) { self = .list(elements) }

    fileprivate init<Integer: FixedWidthInteger & ConvertibleToBytes>(_ value: Integer, as type: DescType) {
        self = Double(exactly: value).map(Self.number) ?? .opaque(type: type, data: RawSpan(bytesOf: value).withUnsafeBytes { unsafe Data($0) }, value: String(value))
    }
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

    public func encode(to encoder: any Encoder) throws(any Error) {
        func tagged<each Value: Encodable>(_ tag: Tag, _ fields: repeat (Key, (each Value)?)) throws(any Error) {
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(tag, forKey: .tag)
            repeat try container.encodeIfPresent((each fields).1, forKey: (each fields).0)
        }
        switch self {
        case .null: try Never?.none.encode(to: encoder)
        case .bool(let value): try value.encode(to: encoder)
        case .number(let value): try value.encode(to: encoder)
        case .text(let value): try value.encode(to: encoder)
        case .list(let items): try items.encode(to: encoder)
        case .record(DescType(typeAERecord), let entries) where entries[Key.tag.rawValue] == nil: try entries.encode(to: encoder)
        case .record(let type, let entries): try tagged(.record, (.type, type.codeString), (.fields, entries))
        case .type(let name): try tagged(.type, (.name, name))
        case .enumerator(let name): try tagged(.enumerator, (.name, name))
        case .date(let date): try tagged(.date, (.date, date.formatted(.fractionalISO8601)))
        case .file(let url): try tagged(.file, (.url, url))
        case .specifier(let desiredClass, let form, let key, let container): try tagged(.specifier, (.class, desiredClass), (.form, form), (.key, key), (.container, container))
        case .opaque(let type, let data, let value): try tagged(.opaque, (.type, type.codeString), (.data, data), (.value, value))
        }
    }

    private static func code(in fields: KeyedDecodingContainer<Key>) throws(any Error) -> DescType {
        let text = try fields.decode(String.self, forKey: .type)
        return try DecodingError.require(DescType(codeString: text), or: .dataCorruptedError(forKey: .type, in: fields, debugDescription: "invalid four-character code: \(text)"))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSAppleEventDescriptor {
    fileprivate static func scalar<Value: ConvertibleToBytes>(_ value: Value, as type: DescType) -> NSAppleEventDescriptor? {
        RawSpan(bytesOf: value).withUnsafeBytes { bytes in unsafe NSAppleEventDescriptor(descriptorType: type, bytes: bytes.baseAddress, length: bytes.count) }
    }

    fileprivate func scalar<Value: ConvertibleFromBytes>(_ type: Value.Type) -> Value? {
        let payload = data
        return payload.count == MemoryLayout<Value>.size ? payload.bytes.load(fromByteOffset: 0, as: type) : nil
    }

    func scalarValue(or fallback: () -> AppleEventValue? = { nil }) -> AppleEventValue? {
        let type = descriptorType
        func real(_ value: Double) -> AppleEventValue? { value.isFinite ? .number(value) : nil }
        return switch type {
        case DescType(typeSInt16): scalar(Int16.self).map { .number(Double($0)) }
        case DescType(typeUInt16): scalar(UInt16.self).map { .number(Double($0)) }
        case DescType(typeSInt32): scalar(Int32.self).map { .number(Double($0)) }
        case DescType(typeUInt32): scalar(UInt32.self).map { .number(Double($0)) }
        case DescType(typeSInt64): scalar(Int64.self).map { AppleEventValue($0, as: type) }
        case DescType(typeUInt64): scalar(UInt64.self).map { AppleEventValue($0, as: type) }
        case DescType(typeIEEE32BitFloatingPoint): scalar(Float.self).flatMap { real(Double($0)) }
        case DescType(typeIEEE64BitFloatingPoint): scalar(Double.self).flatMap(real)
        case DescType(typeFixed): scalar(Int32.self).map { .number(Double($0) / Double(1 << Int16.bitWidth)) }
        case DescType(typeChar), DescType(typeCString), DescType(typePString), DescType(typeUnicodeText), DescType(typeUTF8Text), DescType(typeUTF16ExternalRepresentation), DescType(typeStyledText),
            DescType(typeIntlText):
            stringValue.map(AppleEventValue.text)
        default: fallback()
        }
    }
}

extension AppleEventValue {

    // --- [DECODING]

    init(_ descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary, remainingDepth: Int? = nil) {
        let depth = remainingDepth ?? 128
        let type = descriptor.descriptorType
        let child = { (value: NSAppleEventDescriptor) in Self(value, in: dictionary, remainingDepth: depth - 1) }
        func opaque(_ value: String? = nil) -> Self { .opaque(type: type, data: descriptor.data, value: value) }
        let decoded: Self? =
            switch type {
            case _ where depth < 0: nil
            case DescType(typeObjectSpecifier): Self.specifierValue(of: descriptor, in: dictionary, decoding: child, atLimit: depth == 0)
            case DescType(typeNull): .null
            case DescType(typeTrue): .bool(true)
            case DescType(typeFalse): .bool(false)
            case DescType(typeBoolean): descriptor.scalar(UInt8.self).map { .bool($0 != 0) }
            case DescType(typeData), DescType(typeJPEG), DescType(typeTIFF), DescType(typeGIF), DescType(typePict), DescType(typeEPS), DescType(typePixelMap), DescType(0x504E_4766): nil
            case DescType(typeAEList): Self.listValue(of: descriptor, decoding: child)
            case DescType(typeType), DescType(typeKeyword):
                descriptor.scalar(FourCharCode.self).map { code in
                    type == DescType(typeType) && code == FourCharCode(cMissingValue) ? .null : .type(ScriptingDictionary.name(of: code, in: [dictionary.types, dictionary.properties]))
                }
            case DescType(typeEnumerated): descriptor.scalar(FourCharCode.self).map { .enumerator(ScriptingDictionary.name(of: $0, in: [dictionary.enumerators])) }
            case DescType(typeAbsoluteOrdinal): Self.ordinal(descriptor)
            case DescType(typeFileURL), DescType(typeBookmarkData), DescType(typeAlias), DescType(typeFSRef): descriptor.fileURLValue.map(Self.file)
            case DescType(typeLongDateTime): descriptor.data.count == MemoryLayout<Int64>.size ? descriptor.dateValue.map(Self.date) : nil
            case DescType(typeCFAbsoluteTime): descriptor.scalar(TimeInterval.self).flatMap { $0.isFinite ? .date(Date(timeIntervalSinceReferenceDate: $0)) : nil }
            case DescType(typeISO8601DateTime): String(validating: descriptor.data, as: UTF8.self).flatMap { try? Date($0, strategy: .iso8601) }.map(Self.date) ?? descriptor.dateValue.map(Self.date)
            default:
                descriptor.scalarValue {
                    descriptor.isRecordDescriptor
                        ? Self.recordValue(of: descriptor, in: dictionary, decoding: child)
                        : opaque(descriptor.stringValue ?? descriptor.coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint)).map { String($0.doubleValue) })
                }
            }
        self = decoded ?? opaque()
    }

    private static func ordinal(_ descriptor: NSAppleEventDescriptor) -> Self? {
        let type = descriptor.descriptorType
        let code = descriptor.scalar(FourCharCode.self)
        return Ordinal.allCases.first { $0.traits.type == type && $0.traits.code == code }.map { .text($0.rawValue) }
    }

    private static func specifierValue(of descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary, decoding child: (NSAppleEventDescriptor) -> Self, atLimit: Bool) -> Self? {
        let desired = descriptor.forKeyword(AEKeyword(keyAEDesiredClass))?.scalar(FourCharCode.self)
        let code = descriptor.forKeyword(AEKeyword(keyAEKeyForm))?.scalar(DescType.self)
        let form = KeyForm.allCases.first { $0.code == code }
        switch (desired, form, descriptor.forKeyword(AEKeyword(keyAEKeyData)), descriptor.forKeyword(AEKeyword(keyAEContainer))) {
        case (let desired?, let form?, let key?, let parent?):
            let container = child(parent)
            let scope = dictionary.classCode(of: container)
            let value: Self =
                switch form {
                case _ where atLimit: child(key)
                case .property where key.descriptorType == DescType(typeType) || key.descriptorType == DescType(typeKeyword):
                    key.scalar(FourCharCode.self).map { .type(ScriptingDictionary.name(of: $0, in: dictionary.scope(scope))) } ?? child(key)
                case .relative where key.descriptorType == DescType(typeEnumerated): ordinal(key) ?? child(key)
                case .property, .index, .relative, .name, .id, .range, .test, .whose: child(key)
                }
            return .specifier(class: ScriptingDictionary.name(of: desired, in: dictionary.classes(in: scope)), form: form, key: value, container: container)
        default: return recordValue(of: descriptor, in: dictionary, decoding: child)
        }
    }

    private static func listValue(of descriptor: NSAppleEventDescriptor, decoding child: (NSAppleEventDescriptor) -> Self) -> Self? {
        let count = descriptor.numberOfItems
        let items = (1..<count + 1).compactMap { index in descriptor.atIndex(index).map(child) }
        return items.count == count ? .list(items) : nil
    }

    private static func recordValue(of descriptor: NSAppleEventDescriptor, in dictionary: ScriptingDictionary, decoding child: (NSAppleEventDescriptor) -> Self) -> Self? {
        let scope = dictionary.scope(descriptor.forKeyword(AEKeyword(pClass))?.typeCodeValue ?? descriptor.descriptorType)
        let user = descriptor.forKeyword(AEKeyword(keyASUserRecordFields))
        let labels = user?.numberOfItems ?? 0
        let labelled: [(String, Self)] = stride(from: 1, to: labels, by: 2).compactMap { index in
            (user?.atIndex(index)?.stringValue).flatMap { label in user?.atIndex(index + 1).map { value in (label, child(value)) } }
        }
        let names = Set(labelled.lazy.map(\.0))
        let count = descriptor.numberOfItems
        let keyed: [(String, Self)] = (1..<count + 1).compactMap { index in
            let keyword = descriptor.keywordForDescriptor(at: index)
            return keyword == AEKeyword(keyASUserRecordFields)
                ? nil
                : descriptor.atIndex(index).map { value in
                    let name = ScriptingDictionary.name(of: keyword, in: scope)
                    return (names.contains(name) ? keyword.codeString : name, child(value))
                }
        }
        let fields = Dictionary(chain(keyed, labelled)) { first, _ in first }
        let complete = user.map { $0.descriptorType == DescType(typeAEList) && labelled.count * 2 == labels } ?? true
        let expected = count - (user == nil ? 0 : 1)
        return complete && keyed.count == expected && fields.count == expected + labelled.count ? .record(type: descriptor.descriptorType, fields: fields) : nil
    }

    // --- [ENCODING]

    func descriptor(as types: Set<ScriptingDictionary.TypeName> = [], in dictionary: ScriptingDictionary) throws(ApplicationError) -> NSAppleEventDescriptor {
        switch self {
        case .null: .null()
        case .bool(let value): NSAppleEventDescriptor(boolean: value)
        case .number(let value) where !value.isFinite: throw .encodingFailed
        case .number(let value) where types.contains(.primitive(.integer)): try Self.numberDescriptor(value)
        case .number(let value): NSAppleEventDescriptor(double: value)
        case .text(let text) where types.isSubset(of: [.primitive(.text), .primitive(.any)]): NSAppleEventDescriptor(string: text)
        case .text(let text): try Self.textDescriptor(text, as: types, in: dictionary)
        case .list(let items): try NSAppleEventDescriptor.list(items.mapCollectingErrors { item throws(ApplicationError) in try item.descriptor(as: types, in: dictionary) })
        case .record(let type, let fields): try Self.recordDescriptor(type, fields, in: dictionary)
        case .type(let name): try NSAppleEventDescriptor(typeCode: ScriptingDictionary.resolve(name, in: [dictionary.types, dictionary.properties]).get().code)
        case .enumerator(let name): try NSAppleEventDescriptor(enumCode: ScriptingDictionary.resolve(name, in: [dictionary.enumerators(of: types), dictionary.enumerators]).get().code)
        case .date(let date): try Self.dateDescriptor(date).get()
        case .file(let url): try Self.fileDescriptor(url, for: types)
        case .specifier(let desiredClass, let form, let key, let container): try Self.specifierDescriptor(desiredClass, form: form, key: key, container: container, in: dictionary)
        case .opaque(let type, let data, _): try ApplicationError.require(NSAppleEventDescriptor(descriptorType: type, data: data), or: .encodingFailed)
        }
    }

    private static func encoded(_ descriptor: NSAppleEventDescriptor?) -> Result<NSAppleEventDescriptor, ApplicationError> { descriptor.map(Result.success) ?? .failure(.encodingFailed) }

    private static func numberDescriptor(_ value: Double) throws(ApplicationError) -> NSAppleEventDescriptor {
        switch Int64(exactly: value) {
        case let signed?:
            switch Int32(exactly: signed) {
            case let short?: NSAppleEventDescriptor(int32: short)
            case nil: try ApplicationError.require(NSAppleEventDescriptor.scalar(signed, as: DescType(typeSInt64)), or: .encodingFailed)
            }
        case nil:
            switch UInt64(exactly: value) {
            case let unsigned?: try ApplicationError.require(NSAppleEventDescriptor.scalar(unsigned, as: DescType(typeUInt64)), or: .encodingFailed)
            case nil: NSAppleEventDescriptor(double: value)
            }
        }
    }

    private static func dateDescriptor(_ date: Date) -> Result<NSAppleEventDescriptor, ApplicationError> {
        let seconds = date.timeIntervalSinceReferenceDate
        return Int64(exactly: seconds) != nil
            ? .success(NSAppleEventDescriptor(date: date)) : encoded(seconds.isFinite ? NSAppleEventDescriptor.scalar(seconds, as: DescType(typeCFAbsoluteTime)) : nil)
    }

    private static func textDescriptor(_ text: String, as types: Set<ScriptingDictionary.TypeName>, in dictionary: ScriptingDictionary) throws(ApplicationError) -> NSAppleEventDescriptor {
        let enumerators = dictionary.enumerators(of: types)
        let named: Result<NSAppleEventDescriptor, ApplicationError>? =
            switch enumerators.matches(text) {
            case let terms?: ScriptingDictionary.Term.resolve(text, among: terms, subject: "term", candidates: enumerators.visibleNames).map { NSAppleEventDescriptor(enumCode: $0.code) }
            case nil where types.contains(.primitive(.type)): ScriptingDictionary.resolve(text, in: [dictionary.types, dictionary.properties]).map { NSAppleEventDescriptor(typeCode: $0.code) }
            case nil: nil
            }
        lazy var date = types.contains(.primitive(.date)) ? Result { try Date(text, strategy: .iso8601) }.mapError { ApplicationError($0) }.flatMap(dateDescriptor) : nil
        lazy var file =
            types.isDisjoint(with: [.primitive(.file), .primitive(.alias), .primitive(.fileSpecification)])
            ? nil : Result { () throws(ApplicationError) in try fileDescriptor(text.hasPrefix("/") ? URL(filePath: text) : URL(string: text), for: types) }
        switch named {
        case .success(let descriptor)?: return descriptor
        case .failure(.unmatched(let miss))? where miss.reason == .ambiguous: throw .unmatched(miss)
        default:
            switch date?.success ?? file?.success {
            case let descriptor?: return descriptor
            case nil:
                return switch ApplicationError([named?.failure, date?.failure, file?.failure]) {
                case let failure? where types.isDisjoint(with: [.primitive(.text), .primitive(.any)]): throw failure
                case nil, .some: NSAppleEventDescriptor(string: text)
                }
            }
        }
    }

    private static func fileDescriptor(_ url: URL?, for types: Set<ScriptingDictionary.TypeName>) throws(ApplicationError) -> NSAppleEventDescriptor {
        let file = try ApplicationError.require(url, or: .encodingFailed)
        try ApplicationError.require(file.isFileURL, .encodingFailed)
        let alias = types.contains(.primitive(.alias)) && types.isDisjoint(with: [.primitive(.file), .primitive(.fileSpecification)])
        return try alias
            ? ApplicationError.require(
                NSAppleEventDescriptor(descriptorType: DescType(typeBookmarkData), data: ApplicationError.catching { try file.bookmarkData() })?.coerce(toDescriptorType: DescType(typeAlias)),
                or: .encodingFailed) : NSAppleEventDescriptor(fileURL: file)
    }

    private static func recordDescriptor(_ type: DescType, _ fields: [String: Self], in dictionary: ScriptingDictionary) throws(ApplicationError) -> NSAppleEventDescriptor {
        let sorted = fields.sorted { left, right in left.key < right.key }
        let classed = sorted.first { label, _ in ScriptingDictionary.resolve(label, in: [dictionary.properties]).success?.code == FourCharCode(pClass) }?.value
        let scopes = dictionary.scope(classed.flatMap(dictionary.classCode(of:)) ?? type)
        let entries = try sorted.mapCollectingErrors { label, value throws(ApplicationError) in
            let term: ScriptingDictionary.Term? =
                switch ScriptingDictionary.resolve(label, in: scopes) {
                case .success(let term): term
                case .failure(.unmatched(let miss)) where miss.reason == .missing: nil
                case .failure(let error): throw error
                }
            return (keyword: term?.code, label: label, descriptor: try value.descriptor(as: term?.types(for: value) ?? [], in: dictionary))
        }
        let keyed: [(AEKeyword, NSAppleEventDescriptor)] = entries.compactMap { entry in entry.keyword.map { keyword in (keyword, entry.descriptor) } }
        let user: [NSAppleEventDescriptor] = entries.lazy.filter { $0.keyword == nil }.flatMap { [NSAppleEventDescriptor(string: $0.label), $0.descriptor] }
        let record = user.isEmpty ? keyed : keyed + [(AEKeyword(keyASUserRecordFields), NSAppleEventDescriptor.list(user))]
        return try ApplicationError.require(NSAppleEventDescriptor.record(record.requiringUniqueKeywords(), as: type), or: .encodingFailed)
    }

    private static func specifierDescriptor(_ desiredClass: String, form: KeyForm, key: Self, container: Self, in dictionary: ScriptingDictionary) throws(ApplicationError) -> NSAppleEventDescriptor {
        let containerClass = dictionary.classCode(of: container)
        let desired: Result<FourCharCode, ApplicationError> =
            form == .property ? .success(FourCharCode(cProperty)) : ScriptingDictionary.resolve(desiredClass, in: dictionary.classes(in: containerClass)).map(\.code)
        let selection: Result<NSAppleEventDescriptor, ApplicationError> =
            switch (form, key) {
            case (.property, .text(let name)), (.property, .type(let name)): ScriptingDictionary.resolve(name, in: dictionary.scope(containerClass)).map { NSAppleEventDescriptor(typeCode: $0.code) }
            case (.index, .text(let text)), (.relative, .text(let text)):
                switch Ordinal(rawValue: text) {
                case let ordinal? where ordinal.traits.form == form: encoded(ordinal.key)
                default: .failure(.unmatched(SearchError(subject: "ordinal (\(form.rawValue))", query: text, candidates: Ordinal.allCases.filter { $0.traits.form == form }.map(\.rawValue))))
                }
            case (.index, .number(let value)): encoded(Int32(exactly: value).map(NSAppleEventDescriptor.init(int32:)))
            case (.relative, .number): .failure(.encodingFailed)
            default: Result { () throws(ApplicationError) in try key.descriptor(as: [.primitive(.integer)], in: dictionary) }
            }
        let (resolved, keyData, containerData) = try ApplicationError.combine(desired, selection, Result { () throws(ApplicationError) in try container.descriptor(in: dictionary) })
        return try ApplicationError.require(NSAppleEventDescriptor.specifier(resolved, form: form, key: keyData, in: containerData), or: .encodingFailed)
    }
}
