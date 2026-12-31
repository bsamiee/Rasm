package import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
public import CasePaths
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Desktop
public import Encoding
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

package protocol AttributeProjecting {
    var string: String? { get }
    var geometry: (point: CGPoint?, size: CGSize?) { get }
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
            return switch (Int128(input), Double(input)) {
            case (let integer?, _): Double(exactly: integer)
            case (nil, let number?) where number.isFinite && input.wholeMatch(of: /[+-]?[0-9]+/) == nil: number
            case (nil, _): UInt128(input).flatMap(Double.init(exactly:))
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

    package var accessibility: CFTypeRef? {
        switch self {
        case .bool(let flag): flag as NSNumber
        case .number(let number): AttributeValue<AXElementHandle>.real(value: number).accessibility
        case .text(let text): text as CFString
        case .date(let date): AttributeValue<AXElementHandle>.date(value: date).accessibility
        case .rect(let frame): AttributeValue<AXElementHandle>.rect(value: frame).accessibility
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

    public static func integer(value: Int) -> Self { .integer(value: AttributeInteger(value)) }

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
        case .real(let number): number
        default: nil
        }
    }

    public var index: Int? {
        let position = integer ?? self[case: \.unsigned].flatMap { Int(exactly: $0.value) } ?? self[case: \.real].flatMap(Int.init(exactly:))
        return switch position {
        case let index? where (0..<NSNotFound).contains(index): index
        default: nil
        }
    }

    public var characterRange: Range<Int>? {
        switch self {
        case .range(let location, let length) where location >= 0 && length >= 0 && length < NSNotFound - location: location..<(location + length)
        default: nil
        }
    }

    public static func characterRange(_ range: Range<Int>) -> Self {
        switch (range.lowerBound, range.upperBound) {
        case (0..., ..<NSNotFound): .range(location: range.lowerBound, length: range.count)
        default: .malformed
        }
    }

    public var documentURL: URL? { self[case: \.url] ?? self[case: \.text].flatMap { $0.hasPrefix("/") ? URL(filePath: $0) : URL(string: $0) } }

    public var string: String? { self[case: \.text] ?? self[case: \.attributedText]?.text }

    package var geometry: (point: CGPoint?, size: CGSize?) { (self[case: \.point], self[case: \.size]) }

    public var scalar: AttributeScalar? {
        switch self {
        case .integer(let signed) where signed.value.magnitude >= 1 << (Double.significandBitCount + 1): .text(String(signed.value))
        case .unsigned(let unsigned): .text(String(unsigned.value))
        case .integer, .real: number.map(AttributeScalar.number)
        case .text(let value): .text(value)
        case .attributedText(let value): .text(value.text)
        case .url(let value): .text(value.absoluteString)
        case .bool(let value): .bool(value)
        case .date(let value): .date(value)
        case .rect(let value): .rect(value)
        default: nil
        }
    }

    // --- [REFERENCES]

    public var elements: [Element] { self[case: \.element].map { [$0] } ?? self[case: \.list]?.compactMap(\.element) ?? [] }

    var reference: Result<Element, AccessibilityError> {
        switch self {
        case .element(let element): .success(element)
        case .refused(.known(let status)): .failure(AccessibilityError(status))
        case .null: .failure(.null)
        case .unresolved, .truncated: .failure(.incomplete(.unavailable))
        default: .failure(.malformed)
        }
    }

    public var references: [Element] {
        switch self {
        case .element(let element): [element]
        case .list(let list): list.flatMap(\.references)
        case .record(let fields): Self.references(in: fields)
        case .attributedText(let text): text.runs.flatMap { Self.references(in: $0.attributes) }
        default: []
        }
    }

    private static func references(in fields: [String: Self]) -> [Element] { fields.sorted { first, second in first.key < second.key }.flatMap(\.value.references) }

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
            let bound = bind(element)
            failures[leaf] = bound?[case: \.failure]
            return bound?[case: \.success].map(AttributeValue<Other>.element(id:)) ?? .unresolved
        }
        return (value, failures)
    }

    private func remapping<Other: Hashable & Sendable, Failure: Error>(_ transform: (Element, _ leaf: Int) throws(Failure) -> AttributeValue<Other>) throws(Failure) -> AttributeValue<Other> {
        var leaf = 0
        return try remapping(from: &leaf, transform)
    }

    private func remapping<Other: Hashable & Sendable, Failure: Error>(
        from leaf: inout Int, _ transform: (Element, Int) throws(Failure) -> AttributeValue<Other>
    ) throws(Failure) -> AttributeValue<Other> {
        let start = leaf
        defer { leaf = max(leaf, start + 1) }
        func fields(_ input: [String: Self]) throws(Failure) -> [String: AttributeValue<Other>] {
            let ordered = input.sorted { first, second in first.key < second.key }
            return Dictionary(uniqueKeysWithValues: try ordered.map { key, value throws(Failure) in (key, try value.remapping(from: &leaf, transform)) })
        }
        return switch self {
        case .element(let element): try transform(element, start)
        case .list(let values): .list(values: try values.map { value throws(Failure) in try value.remapping(from: &leaf, transform) })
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

    package var accessibility: CFTypeRef? {
        switch self {
        case .integer(let number): number.value as NSNumber
        case .unsigned(let number): number.value as NSNumber
        case .url(let url): url as CFURL
        case .data(let data): data as CFData
        case .attributedText(let value): value.accessibility
        case .point(let point) where point.isFinite: AXValue.encode(point)
        case .size(let size) where size.isFinite: AXValue.encode(size)
        case .rect(let frame) where frame.origin.isFinite && frame.size.isFinite: AXValue.encode(frame)
        case .range: characterRange.flatMap { AXValue.encode(CFRange(location: $0.lowerBound, length: $0.count)) }
        case .element(let handle): handle.element
        case .list(let values): Self.encode(values)
        case .record(let fields): Self.encode(fields)
        case .color(let red, let green, let blue, let alpha) where [red, green, blue, alpha].allSatisfy(\.isFinite): CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
        case .null: kCFNull
        case .real(let number) where number.isFinite: number as NSNumber
        case .date(let date) where date.timeIntervalSinceReferenceDate.isFinite: CFDateCreate(nil, date.timeIntervalSinceReferenceDate)
        case .bool(let flag): flag as NSNumber
        case .text(let text): text as CFString
        default: nil
        }
    }

    private static func encode(_ values: [Self]) -> CFArray? {
        let encoded = values.compactMap(\.accessibility)
        return encoded.count == values.count ? encoded as CFArray : nil
    }

    private static func encode(_ fields: [String: Self]) -> CFDictionary? {
        let encoded = fields.compactMapValues(\.accessibility)
        return encoded.count == fields.count ? encoded as CFDictionary : nil
    }

    // --- [DECODING]

    static func observe(_ value: CFTypeRef) -> AttributeObservation<AXElementHandle> { .init(answer: .success, raw: value) }

    package static func decode(_ value: CFTypeRef) -> Self? { decode(value, decoding: .init()) }

    static func decode(_ value: CFTypeRef, decoding: AttributeDecoding) -> Self? {
        switch CFGetTypeID(value) {
        case CFBooleanGetTypeID(), CFNumberGetTypeID(): (value as? NSNumber).flatMap(numeric)
        case CFStringGetTypeID(): .text(value: unsafe unsafeDowncast(value, to: CFString.self) as String)
        case CFDateGetTypeID():
            switch unsafe unsafeDowncast(value, to: CFDate.self) as Date {
            case let date where date.timeIntervalSinceReferenceDate.isFinite: .date(value: date)
            default: nil
            }
        case CFURLGetTypeID(): .url(value: unsafe unsafeDowncast(value, to: CFURL.self) as URL)
        case CFDataGetTypeID(): .data(value: unsafe unsafeDowncast(value, to: CFData.self) as Data)
        case CFNullGetTypeID(): .null
        case CFArrayGetTypeID(), CFDictionaryGetTypeID(), CFAttributedStringGetTypeID(): decoding.descend(into: value) { container(value, decoding: decoding) }
        case CGColor.typeID:
            CGColorSpace(name: CGColorSpace.sRGB).flatMap { space in unsafe unsafeDowncast(value, to: CGColor.self).converted(to: space, intent: .defaultIntent, options: nil)?.components }.flatMap {
                parts in
                switch parts.count {
                case 4 where parts.allSatisfy(\.isFinite): .color(red: parts[0], green: parts[1], blue: parts[2], alpha: parts[3])
                default: nil
                }
            }
        case AXUIElement.typeID: .element(id: AXElementHandle(unsafe unsafeDowncast(value, to: AXUIElement.self)))
        case AXValue.typeID: unboxed(unsafe unsafeDowncast(value, to: AXValue.self))
        default: nil
        }
    }

    private static func container(_ value: CFTypeRef, decoding: AttributeDecoding) -> Self? {
        let nested = { (member: CFTypeRef) in decode(member, decoding: decoding) ?? .malformed }
        switch CFGetTypeID(value) {
        case CFArrayGetTypeID():
            let objects = unsafe unsafeDowncast(value, to: CFArray.self).objects
            return .list(values: objects.prefix(decoding.take(objects.count, upTo: decoding.arrayLimit)).map { $0.map(nested) ?? .malformed })
        case CFDictionaryGetTypeID():
            let count = CFDictionaryGetCount(unsafe unsafeDowncast(value, to: CFDictionary.self))
            switch decoding.take(count, minimum: count) {
            case count:
                return (value as? [String: AnyObject]).flatMap { fields in
                    let ordered = fields.sorted { left, right in left.key < right.key }
                    return fields.count == count ? .record(fields: Dictionary(uniqueKeysWithValues: ordered.map { ($0.key, nested($0.value)) })) : nil
                }
            default: return .truncated
            }
        default: return (value as? NSAttributedString).map { .attributedText(value: AttributedText($0, limits: decoding, decoding: nested)) }
        }
    }

    private static func numeric(_ number: NSNumber) -> Self? {
        switch JSONValue(number) {
        case .bool(let flag): .bool(value: flag)
        case .integer(let value): Int(exactly: value).map(Self.integer(value:)) ?? UInt(exactly: value).map { .unsigned(value: AttributeInteger($0)) }
        case .number(let value) where value.isFinite: .real(value: value)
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
    fileprivate init(_ styled: NSAttributedString, limits: AttributeDecoding, decoding decode: (CFTypeRef) -> AttributeValue<AXElementHandle>) {
        var runs: [Run] = []
        unsafe styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length), options: .longestEffectiveRangeNotRequired) { fields, range, stop in
            switch limits {
            case _ where limits.take(1, upTo: limits.arrayLimit - runs.count) == 0 || limits.take(fields.count, minimum: fields.count) < fields.count: unsafe stop.pointee = true
            default:
                let ordered = fields.sorted { left, right in left.key.rawValue < right.key.rawValue }
                let attributes = Dictionary(uniqueKeysWithValues: ordered.map { key, value in (key.rawValue, decode(value as CFTypeRef)) })
                runs.append(Run(range: range.location..<(range.location + range.length), attributes: attributes))
            }
        }
        self.init(styled.string, runs: runs)
    }

    package var accessibility: CFAttributedString? {
        let text = NSMutableAttributedString(string: text)
        let encoded = runs.compactMap { run -> (range: NSRange, fields: [NSAttributedString.Key: Any])? in
            let fields = run.attributes.compactMapValues(\.accessibility)
            let isValid = run.range.lowerBound >= 0 && run.range.upperBound <= text.length && fields.count == run.attributes.count
            return isValid ? (NSRange(run.range), Dictionary(uniqueKeysWithValues: fields.map { key, value in (NSAttributedString.Key(key), value as Any) })) : nil
        }
        let isComplete = encoded.count == runs.count
        (isComplete ? encoded : []).forEach { text.setAttributes($0.fields, range: $0.range) }
        return isComplete ? text as CFAttributedString : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Key == NSAccessibility.Attribute, Value: AttributeProjecting {
    package var role: NSAccessibility.Role? { text(.role).map(NSAccessibility.Role.init(rawValue:)) }

    package var subrole: NSAccessibility.Subrole? { text(.subrole).map(NSAccessibility.Subrole.init(rawValue:)) }

    package var frame: CGRect? { self[.position]?.geometry.point.flatMap { origin in self[.size]?.geometry.size.map { size in CGRect(origin: origin, size: size) } } }

    package func text(_ attribute: NSAccessibility.Attribute) -> String? { self[attribute]?.string.flatMap { $0.isEmpty ? nil : $0 } }
}

extension CFArray {
    var objects: some RandomAccessCollection<AnyObject?> {
        (0..<CFArrayGetCount(self)).lazy.map { index in unsafe CFArrayGetValueAtIndex(self, index).map { pointer in unsafe Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue() } }
    }
}
