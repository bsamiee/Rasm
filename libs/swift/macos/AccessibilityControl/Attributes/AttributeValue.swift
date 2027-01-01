package import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
public import CasePaths
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Desktop
public import Encoding
public import Foundation
internal import MemberwiseInit

// --- [VALUES] --------------------------------------------------------------------------

private let extendedSRGB = CGColorSpace(name: CGColorSpace.extendedSRGB)

// --- [TYPES] ---------------------------------------------------------------------------

package protocol AttributeProjecting {
    var string: String? { get }
    var geometry: (point: CGPoint?, size: CGSize?) { get }
    var scalar: AttributeScalar? { get }
}

public enum AttributeScalar: Codable, CustomStringConvertible, Hashable, Sendable {
    case bool(Bool)
    case number(Double)
    case text(String)
    case date(Date)
    case rect(CGRect)

    private struct Timestamp: Codable { let date: Date }

    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        self =
            try value.decodeIfMatching(Bool.self).map(Self.bool) ?? value.decodeIfMatching(Double.self).map(Self.number) ?? value.decodeIfMatching(CGRect.self).map(Self.rect)
            ?? value.decodeIfMatching(String.self).map(Self.text) ?? .date(value.decode(Timestamp.self).date)
    }

    public var description: String {
        switch self {
        case .bool(let flag): String(flag)
        case .number(let number): number.formatted(.roundTripping)
        case .text(let text): text.debugDescription
        case .date(let date): date.formatted(.iso8601)
        case .rect(let frame): "[[\(Self.number(frame.origin.x)), \(Self.number(frame.origin.y))], [\(Self.number(frame.size.width)), \(Self.number(frame.size.height))]]"
        }
    }

    public var number: Double? {
        switch self {
        case .number(let number) where number.isFinite: return number
        case .text(let text):
            let input = text.trimmingCharacters(in: .whitespaces)
            return switch Int128(input) {
            case let integer?: Double(exactly: integer)
            case nil where input.wholeMatch(of: /[+-]?[0-9]+/) != nil: UInt128(input).flatMap(Double.init(exactly:))
            case nil: Double(input).flatMap { $0.isFinite ? $0 : nil }
            }
        case .bool, .date, .number, .rect: return nil
        }
    }

    public var text: String? {
        switch self {
        case .text(let text): text
        case .number: description
        case .bool, .date, .rect: nil
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var value = encoder.singleValueContainer()
        switch self {
        case .bool(let flag): try value.encode(flag)
        case .number(let number): try value.encode(number)
        case .text(let text): try value.encode(text)
        case .date(let date): try value.encode(Timestamp(date: date))
        case .rect(let frame): try value.encode(frame)
        }
    }
}

@MemberwiseInit(.public) public struct AttributedText<Reference: Hashable & Sendable>: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Run: Hashable, Sendable {
        public let range: Range<Int>
        public let attributes: [String: AttributeValue<Reference>]
    }

    @Init(label: "_") public let text: String
    @Init(default: []) public let runs: [Run]
}

extension AttributedText: Encodable where Reference: Encodable {}
extension AttributedText.Run: Encodable where Reference: Encodable {}

@MemberwiseInit(.public) public struct AttributeInteger<Value: FixedWidthInteger & Sendable>: Codable, Hashable, Sendable {
    @Init(label: "_") public let value: Value

    public init(from decoder: any Decoder) throws(any Error) {
        let input = try decoder.singleValueContainer()
        self.value =
            switch Value(try input.decode(String.self)) {
            case let number?: number
            case nil: throw DecodingError.dataCorruptedError(in: input, debugDescription: "Invalid \(Value.self)")
            }
    }

    public func encode(to encoder: any Encoder) throws(any Error) { try String(value).encode(to: encoder) }
}

@CasePathable @dynamicMemberLookup @TaggedEncodable public enum AttributeValue<Element: Hashable & Sendable>: AttributeProjecting, Hashable, Sendable {
    case bool(value: Bool)
    case integer(value: AttributeInteger<Int>)
    case unsigned(value: AttributeInteger<UInt>)
    case real(value: Double)
    case text(value: String)
    case attributedText(value: AttributedText<Element>)
    case data(value: Data)
    case date(value: Date)
    case url(value: URL)
    case point(value: CGPoint)
    case size(value: CGSize)
    case rect(value: CGRect)
    case color(red: Double, green: Double, blue: Double, alpha: Double)
    case range(location: Int, length: Int)
    case element(id: Element)
    case list(values: [Self])
    case record(fields: [String: Self])
    case refused(error: OpenEnum<AXError>)
    case null
    case malformed
    case unresolved
    case truncated

    package init(_ scalar: AttributeScalar) {
        self =
            switch scalar {
            case .bool(let flag): .bool(value: flag)
            case .number(let number): .real(value: number)
            case .text(let text): .text(value: text)
            case .date(let date): .date(value: date)
            case .rect(let frame): .rect(value: frame)
            }
    }

    public static func integer(value: Int) -> Self { .integer(value: AttributeInteger(value)) }

    public static func characterRange(_ range: Range<Int>) -> Self {
        switch (range.lowerBound, range.upperBound) {
        case (0..., ..<NSNotFound): .range(location: range.lowerBound, length: range.count)
        default: .malformed
        }
    }

    // --- [PROJECTIONS]

    public var integer: Int? { self[case: \.integer]?.value }

    public var flag: Bool? {
        switch self {
        case .bool(let flag): flag
        case .integer(let integer) where (0...1).contains(integer.value): integer.value == 1
        case .unsigned(let integer) where integer.value <= 1: integer.value == 1
        default: nil
        }
    }

    public var number: Double? {
        switch self {
        case .integer(let number): Double(exactly: number.value)
        case .unsigned(let number): Double(exactly: number.value)
        case .real(let number) where number.isFinite: number
        default: nil
        }
    }

    public var index: Int? {
        let position: Int? =
            switch self {
            case .integer(let number): number.value
            case .unsigned(let number): Int(exactly: number.value)
            case .real(let number): Int(exactly: number)
            default: nil
            }
        return position.flatMap { (0..<NSNotFound).contains($0) ? $0 : nil }
    }

    public var characterRange: Range<Int>? {
        switch self {
        case .range(let location, let length) where location >= 0 && length >= 0 && length < NSNotFound - location: location..<(location + length)
        default: nil
        }
    }

    public var documentURL: URL? { self[case: \.url] ?? self[case: \.text].flatMap { $0.hasPrefix("/") ? URL(filePath: $0) : URL(string: $0) } }

    public var string: String? {
        switch self {
        case .text(let text): text
        case .attributedText(let text): text.text
        default: nil
        }
    }

    public var scalar: AttributeScalar? {
        switch self {
        case .integer(let signed): signed.value.magnitude >= 1 << (Double.significandBitCount + 1) ? .text(String(signed.value)) : .number(Double(signed.value))
        case .unsigned(let unsigned): .text(String(unsigned.value))
        case .real(let number) where number.isFinite: .number(number)
        case .text(let value): .text(value)
        case .attributedText(let value): .text(value.text)
        case .url(let value): .text(value.absoluteString)
        case .bool(let value): .bool(value)
        case .date(let value): .date(value)
        case .rect(let value): .rect(value)
        default: nil
        }
    }

    package var geometry: (point: CGPoint?, size: CGSize?) { (self[case: \.point], self[case: \.size]) }

    // --- [REFERENCES]

    public var elements: [Element] {
        switch self {
        case .element(let element): [element]
        case .list(let list): list.compactMap(\.element)
        default: []
        }
    }

    public var references: [Element] {
        switch self {
        case .element(let element): [element]
        case .list(let list): list.flatMap(\.references)
        case .record(let fields): fields.orderedFields.flatMap(\.value.references)
        case .attributedText(let text): text.runs.lazy.flatMap { $0.attributes.orderedFields }.flatMap(\.value.references)
        default: []
        }
    }

    var reference: Result<Element, AccessibilityError> {
        switch self {
        case .element(let element): .success(element)
        case .refused(.known(let status)): .failure(status.responseError())
        case .null: .failure(.null)
        case .unresolved, .truncated: .failure(.incomplete(.unavailable))
        default: .failure(.malformed)
        }
    }

    public func map<Other: Hashable & Sendable, Failure: Error>(_ transform: (Element) throws(Failure) -> Other) throws(Failure) -> AttributeValue<Other> {
        try remapping { element, _ throws(Failure) in .element(id: try transform(element)) }
    }

    public func compactMap<Other: Hashable & Sendable>(_ transform: (Element) -> Other?) -> AttributeValue<Other>? {
        switch self {
        case .element(let id): transform(id).map(AttributeValue<Other>.element(id:))
        default: remapping { element, _ in transform(element).map(AttributeValue<Other>.element(id:)) ?? .malformed }
        }
    }

    public func resolving<Other: Hashable & Sendable>(_ transform: (Element) -> Other?) -> AttributeValue<Other> {
        remapping { element, _ in transform(element).map(AttributeValue<Other>.element(id:)) ?? .unresolved }
    }

    func binding<Other: Hashable & Sendable>(_ bind: (Element) -> Result<Other, AccessibilityError>?) -> (value: AttributeValue<Other>, failures: [Int: AccessibilityError]) {
        var failures: [Int: AccessibilityError] = [:]
        let value: AttributeValue<Other> = remapping { element, leaf in
            let binding = bind(element)
            failures[leaf] = binding?.failure
            return binding?.success.map(AttributeValue<Other>.element(id:)) ?? .unresolved
        }
        return (value, failures)
    }

    private func remapping<Other: Hashable & Sendable, Failure: Error>(_ transform: (Element, _ leaf: Int) throws(Failure) -> AttributeValue<Other>) throws(Failure) -> AttributeValue<Other> {
        var leaf = 0
        func fields(_ input: [String: Self]) throws(Failure) -> [String: AttributeValue<Other>] {
            Dictionary(uniqueKeysWithValues: try input.orderedFields.map { key, value throws(Failure) in (key, try mapped(value)) })
        }
        func mapped(_ value: Self) throws(Failure) -> AttributeValue<Other> {
            let start = leaf
            defer { leaf = max(leaf, start + 1) }
            return switch value {
            case .element(let element): try transform(element, start)
            case .list(let values): .list(values: try values.map(mapped))
            case .record(let record): .record(fields: try fields(record))
            case .attributedText(let value):
                .attributedText(
                    value: AttributedText<Other>(value.text, runs: try value.runs.map { run throws(Failure) in AttributedText<Other>.Run(range: run.range, attributes: try fields(run.attributes)) }))
            case .bool(let flag): .bool(value: flag)
            case .integer(let number): .integer(value: number)
            case .unsigned(let number): .unsigned(value: number)
            case .real(let number): .real(value: number)
            case .text(let text): .text(value: text)
            case .data(let data): .data(value: data)
            case .date(let date): .date(value: date)
            case .url(let url): .url(value: url)
            case .point(let point): .point(value: point)
            case .size(let size): .size(value: size)
            case .rect(let frame): .rect(value: frame)
            case .color(let red, let green, let blue, let alpha): .color(red: red, green: green, blue: blue, alpha: alpha)
            case .range(let location, let length): .range(location: location, length: length)
            case .refused(let error): .refused(error: error)
            case .null: .null
            case .malformed: .malformed
            case .unresolved: .unresolved
            case .truncated: .truncated
            }
        }
        return try mapped(self)
    }
}

extension AttributeValue<AXElementHandle> {

    // --- [REFERENCES]

    func requiredElements(allowingSingle: Bool = false) throws(AccessibilityError) -> [AXUIElement] {
        switch self {
        case .list(let items): try items.map { item throws(AccessibilityError) in try item.reference.get().element }
        case .element where !allowingSingle: throw .malformed
        default: [try reference.get().element]
        }
    }

    // --- [ENCODING]

    package var accessibility: CFTypeRef? { try? encoded() }

    func encoded() throws(AccessibilityError) -> CFTypeRef {
        let native: CFTypeRef? =
            switch self {
            case .integer(let number): number.value as NSNumber
            case .unsigned(let number): number.value as NSNumber
            case .url(let url): url as CFURL
            case .data(let data): data as CFData
            case .attributedText(let value): try value.encoded()
            case .point(let point) where point.isFinite: AXValue.encode(point)
            case .size(let size) where size.isFinite: AXValue.encode(size)
            case .rect(let frame) where frame.origin.isFinite && frame.size.isFinite: AXValue.encode(frame)
            case .range: characterRange.flatMap { AXValue.encode(CFRange(location: $0.lowerBound, length: $0.count)) }
            case .element(let handle): handle.element
            case .list(let values): try values.map { value throws(AccessibilityError) in try value.encoded() } as CFArray
            case .record(let fields): try fields.mapValues { value throws(AccessibilityError) in try value.encoded() } as CFDictionary
            case .color(let red, let green, let blue, let alpha) where red.isFinite && green.isFinite && blue.isFinite && alpha.isFinite:
                extendedSRGB.flatMap { unsafe CGColor(colorSpace: $0, components: [red, green, blue, alpha]) }
            case .null: kCFNull
            case .real(let number) where number.isFinite: number as NSNumber
            case .date(let date) where date.timeIntervalSinceReferenceDate.isFinite: CFDateCreate(nil, date.timeIntervalSinceReferenceDate)
            case .bool(let flag): flag ? kCFBooleanTrue : kCFBooleanFalse
            case .text(let text): text as CFString
            default: nil
            }
        return try native.required(or: .init(.illegalArgument))
    }

    // --- [DECODING]

    package static func decode(_ value: CFTypeRef) -> Self? { decode(value, decoding: .init()) }

    static func decode(_ value: CFTypeRef, decoding: AttributeDecoding) -> Self? {
        defer { extendLifetime(value) }
        func nested(_ member: CFTypeRef?) -> Self { member.flatMap { decode($0, decoding: decoding) } ?? .malformed }
        return switch CFGetTypeID(value) {
        case CFBooleanGetTypeID(), CFNumberGetTypeID(): (value as? NSNumber).flatMap(numeric)
        case CFStringGetTypeID():
            (value as? NSString).flatMap { source in
                let range = CFRange(location: 0, length: source.length)
                let length = CFStringGetBytes(source as CFString, range, CFStringBuiltInEncodings.UTF8.rawValue, 0, false, nil, 0, nil)
                return length == range.length ? .text(value: source as String) : nil
            }
        case CFDateGetTypeID(): (value as? Date).flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? .date(value: $0) : nil }
        case CFURLGetTypeID(): (value as? URL).map(Self.url(value:))
        case CFDataGetTypeID(): (value as? Data).map(Self.data(value:))
        case CFNullGetTypeID(): .null
        case CFArrayGetTypeID():
            decoding.descend(into: value) {
                let objects = unsafe unsafeDowncast(value, to: CFArray.self).objects
                let admitted = decoding.take(objects.count, upTo: decoding.arrayLimit)
                return .list(values: objects.prefix(admitted).map(nested))
            }
        case CFDictionaryGetTypeID():
            decoding.descend(into: value) {
                let count = CFDictionaryGetCount(unsafe unsafeDowncast(value, to: CFDictionary.self))
                return switch decoding.take(count, minimum: count) {
                case count:
                    switch value as? [String: AnyObject] {
                    case let fields? where fields.count == count: .record(fields: Dictionary(uniqueKeysWithValues: fields.orderedFields.lazy.map { ($0.key, nested($0.value)) }))
                    default: nil
                    }
                default: .truncated
                }
            }
        case CFAttributedStringGetTypeID(): decoding.descend(into: value) { (value as? NSAttributedString).flatMap { AttributedText($0, decoding: decoding) }.map(Self.attributedText(value:)) }
        case CGColor.typeID:
            extendedSRGB.flatMap { space in
                let color = unsafe unsafeDowncast(value, to: CGColor.self)
                let converted = color.colorSpace == space ? color : color.converted(to: space, intent: .defaultIntent, options: nil)
                return switch converted?.components {
                case let parts? where parts.count == 4 && parts.allSatisfy(\.isFinite): .color(red: parts[0], green: parts[1], blue: parts[2], alpha: parts[3])
                default: nil
                }
            }
        case AXUIElement.typeID: .element(id: AXElementHandle(unsafe unsafeDowncast(value, to: AXUIElement.self)))
        case AXValue.typeID: unboxed(unsafe unsafeDowncast(value, to: AXValue.self))
        default: nil
        }
    }

    static func observe(_ value: CFTypeRef) -> AttributeObservation<AXElementHandle> { .init(answer: .success, raw: value) }

    private static func numeric(_ number: NSNumber) -> Self? {
        let native = JSONValue(number)
        return switch native {
        case .bool(let flag): .bool(value: flag)
        case .number(let value) where value.isFinite: .real(value: value)
        case .decimal(let value) where value.exponent < 0: Double(exactly: native).map(Self.real(value:))
        case .integer, .unsignedInteger, .decimal: native.whole(as: Int.self).map(Self.integer(value:)) ?? native.whole(as: UInt.self).map { .unsigned(value: AttributeInteger($0)) }
        default: nil
        }
    }

    private static func unboxed(_ boxed: AXValue) -> Self? {
        switch AXValueGetType(boxed) {
        case .cgPoint: boxed.decode(CGPoint.zero, accepting: \.isFinite).map(Self.point(value:))
        case .cgSize: boxed.decode(CGSize.zero, accepting: \.isFinite).map(Self.size(value:))
        case .cgRect: boxed.decode(CGRect.zero) { $0.origin.isFinite && $0.size.isFinite }.map(Self.rect(value:))
        case .cfRange: boxed.decode(CFRange()).flatMap { Self.range(location: $0.location, length: $0.length).characterRange }.map(Self.characterRange(_:))
        case .axError: boxed.decode(AXError.success) { $0 != .success }.map { .refused(error: .known($0)) }
        case .illegal: nil
        @unknown default: nil
        }
    }
}

extension AttributedText<AXElementHandle> {
    fileprivate init?(_ styled: NSAttributedString, decoding: AttributeDecoding) {
        let native = styled as CFAttributedString
        let length = styled.length
        let runs = sequence(state: (offset: 0, remaining: decoding.arrayLimit)) { state -> Result<Run, AccessibilityError>? in
            let offset = state.offset
            switch offset {
            case ..<length where decoding.take(1, upTo: state.remaining) > 0:
                let (fields, range): (CFDictionary?, CFRange) = written(CFRange()) { range in unsafe CFAttributedStringGetAttributes(native, offset, &range) }
                let extent = AttributeValue<AXElementHandle>.range(location: range.location, length: range.length).characterRange
                switch extent {
                case let range? where range.contains(offset) && range.upperBound <= length:
                    state = (range.upperBound, state.remaining - 1)
                    return switch fields.flatMap({ AttributeValue<AXElementHandle>.decode($0, decoding: decoding) }) {
                    case .record(let attributes)?: .success(Run(range: offset..<range.upperBound, attributes: attributes))
                    case .truncated?: nil
                    default: .failure(.malformed)
                    }
                default: return .failure(.malformed)
                }
            default: return nil
            }
        }
        do throws(AccessibilityError) {
            let source = try CFAttributedStringGetString(native).required()
            let text = try (AttributeValue<AXElementHandle>.decode(source, decoding: decoding)?.text).required()
            try AccessibilityError.require(text.utf16.count == length, .malformed)
            try self.init(text, runs: runs.map { run throws(AccessibilityError) in try run.get() })
        } catch { return nil }
    }

    package var accessibility: CFAttributedString? { try? encoded() }

    fileprivate func encoded() throws(AccessibilityError) -> CFAttributedString {
        let length = text.utf16.count
        try AccessibilityError.require(runs.allSatisfy { $0.range.lowerBound >= 0 && $0.range.upperBound <= length }, .init(.illegalArgument))
        let styled = NSMutableAttributedString(string: text) as CFMutableAttributedString
        CFAttributedStringBeginEditing(styled)
        defer { CFAttributedStringEndEditing(styled) }
        try runs.forEach { run throws(AccessibilityError) in
            let fields = try run.attributes.mapValues { value throws(AccessibilityError) in try value.encoded() }
            CFAttributedStringSetAttributes(styled, CFRange(location: run.range.lowerBound, length: run.range.count), fields as CFDictionary, true)
        }
        return styled
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Key == String { fileprivate var orderedFields: [(key: String, value: Value)] { sorted { first, second in first.key < second.key } } }

extension Dictionary where Key == NSAccessibility.Attribute, Value: AttributeProjecting {
    package var role: NSAccessibility.Role? { text(.role).map(NSAccessibility.Role.init(rawValue:)) }
    package var subrole: NSAccessibility.Subrole? { text(.subrole).map(NSAccessibility.Subrole.init(rawValue:)) }
    package var frame: CGRect? {
        switch (self[.position]?.geometry.point, self[.size]?.geometry.size) {
        case (let origin?, let size?): CGRect(origin: origin, size: size)
        default:
            switch self[AccessibilityControl.Element.names.frame.name]?.scalar {
            case .rect(let frame)?: frame
            default: nil
            }
        }
    }

    package func text(_ attribute: NSAccessibility.Attribute) -> String? { self[attribute]?.string.flatMap { $0.isEmpty ? nil : $0 } }
}

extension CFArray {
    var objects: some RandomAccessCollection<AnyObject?> {
        (0..<CFArrayGetCount(self)).lazy.map { index in
            defer { extendLifetime(self) }
            return unsafe CFArrayGetValueAtIndex(self, index).map { pointer in unsafe Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue() }
        }
    }
}
