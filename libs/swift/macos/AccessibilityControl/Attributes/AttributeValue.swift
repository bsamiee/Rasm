internal import Algorithms
public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
public import CasePaths
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Desktop
public import Encoding
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

package protocol AttributeProjecting {
    var string: String? { get }
    var geometry: (point: CGPoint?, size: CGSize?) { get }
    var scalar: AttributeScalar? { get }
}

@CasePathable @dynamicMemberLookup public enum AttributeScalar: Codable, CustomStringConvertible, Hashable, Sendable {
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
            let input = String(text.trimming(while: \.isWhitespace))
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
        public let attributes: [NSAttributedString.Key: AttributeValue<Reference>]
    }

    @Init(label: "_") public let text: String
    @Init(default: []) public let runs: [Run]
}

extension AttributedText: Encodable where Reference: Encodable {}
extension AttributedText.Run: Encodable where Reference: Encodable {
    private enum CodingKeys: CodingKey { case range, attributes }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(range, forKey: .range)
        try container.encode(attributes.stringKeys, forKey: .attributes)
    }
}

extension Dictionary where Key == NSAttributedString.Key { var stringKeys: [String: Value] { [String: Value](uniqueKeysWithValues: map { ($0.key.rawValue, $0.value) }) } }

extension Dictionary where Key == String { var textKeys: [NSAttributedString.Key: Value] { [NSAttributedString.Key: Value](uniqueKeysWithValues: map { (NSAttributedString.Key($0.key), $0.value) }) } }

public enum PathElement: Codable, Hashable, Sendable {
    case move(CGPoint)
    case line(CGPoint)
    case quadratic(control: CGPoint, end: CGPoint)
    case cubic(first: CGPoint, second: CGPoint, end: CGPoint)
    case close

    fileprivate static func elements(of path: CGPath) -> [Self]? {
        var result: [Self]? = []
        unsafe path.applyWithBlock { pointer in
            let element = unsafe pointer.pointee
            switch unsafe element.type {
            case .moveToPoint: unsafe result?.append(.move(element.points[0]))
            case .addLineToPoint: unsafe result?.append(.line(element.points[0]))
            case .addQuadCurveToPoint: unsafe result?.append(.quadratic(control: element.points[0], end: element.points[1]))
            case .addCurveToPoint: unsafe result?.append(.cubic(first: element.points[0], second: element.points[1], end: element.points[2]))
            case .closeSubpath: result?.append(.close)
            @unknown default: result = nil
            }
        }
        return result
    }
}

extension Array where Element == PathElement {
    public var path: CGPath {
        let path = CGMutablePath()
        forEach { element in
            switch element {
            case .move(let point): path.move(to: point)
            case .line(let point): path.addLine(to: point)
            case .quadratic(let control, let end): path.addQuadCurve(to: end, control: control)
            case .cubic(let first, let second, let end): path.addCurve(to: end, control1: first, control2: second)
            case .close: path.closeSubpath()
            }
        }
        return path
    }
}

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
    case color(value: CGColor)
    case path(elements: [PathElement])
    case textMarker(bytes: Data)
    case textMarkerRange(start: Data, end: Data)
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

    init(whole value: some FixedWidthInteger) { self = Int(exactly: value).map(Self.integer(value:)) ?? .unsigned(value: AttributeInteger(UInt(truncatingIfNeeded: value))) }

    public static func integer(value: Int) -> Self { .integer(value: AttributeInteger(value)) }

    public static func characterRange(_ range: Range<Int>) -> Self {
        switch (range.lowerBound, range.upperBound) {
        case (0..., ..<NSNotFound): .range(location: range.lowerBound, length: range.count)
        default: .malformed
        }
    }

    // --- [PROJECTIONS]

    public var integer: Int? { self[case: \.integer]?.value }

    func whole<Number: FixedWidthInteger>(as _: Number.Type = Number.self) -> Number? {
        integer.flatMap { Number(exactly: $0) } ?? self.unsigned.flatMap { Number(exactly: $0.value) } ?? self.real.flatMap { Number(exactly: $0) }
    }

    public var flag: Bool? { self.bool ?? (self.real == nil ? whole(as: Int.self).flatMap { (0...1).contains($0) ? $0 == 1 : nil } : nil) }

    public var number: Double? { integer.flatMap(Double.init(exactly:)) ?? self.unsigned.flatMap { Double(exactly: $0.value) } ?? self.real.flatMap { $0.isFinite ? $0 : nil } }

    public var index: Int? { whole(as: Int.self).flatMap { (0..<NSNotFound).contains($0) ? $0 : nil } }

    var offset: Int? {
        get throws(AccessibilityError) {
            let position = try required(as: { $0.whole(as: Int.self) })
            return [kCFNotFound, NSNotFound].contains(position) ? nil : try required(as: \.index)
        }
    }

    func required<Value>(as project: (Self) -> Value?) throws(AccessibilityError) -> Value { try project(self).required(or: sentinel?.failure ?? .malformed) }

    public var characterRange: Range<Int>? { self[case: \.range].flatMap { location, length in location >= 0 && length >= 0 && length < NSNotFound - location ? location..<(location + length) : nil } }

    public var documentURL: URL? { self[case: \.url] ?? self[case: \.text].flatMap { $0.hasPrefix("/") ? URL(filePath: $0) : URL(string: $0) } }

    public var string: String? { self.text ?? self.attributedText?.text }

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
        case .real, .data, .point, .size, .color, .path, .textMarker, .textMarkerRange, .range, .element, .list, .record, .refused, .null, .malformed, .unresolved, .truncated: nil
        }
    }

    package var geometry: (point: CGPoint?, size: CGSize?) { (self[case: \.point], self[case: \.size]) }

    // --- [REFERENCES]

    public var elements: [Element] { self.element.map { [$0] } ?? self.list?.compactMap(\.element) ?? [] }

    private var nested: [Self] {
        let members: [Self]? = self.list ?? self.record?.orderedFields.map(\.value)
        return members ?? self.attributedText?.runs.flatMap { $0.attributes.stringKeys.orderedFields.map(\.value) } ?? []
    }

    public var references: [Element] { self.element.map { [$0] } ?? nested.flatMap(\.references) }

    var isComplete: Bool { (sentinel == nil || self == .null) && nested.allSatisfy(\.isComplete) }

    var sentinel: (failure: AccessibilityError, xml: [String: String])? {
        switch self {
        case .refused(let status): (status[case: \.known]?.responseError() ?? .malformed, ["state": "refused", "code": String(status.rawValue)])
        case .null: (.null, ["state": "null"])
        case .malformed: (.malformed, ["state": "malformed"])
        case .unresolved: (.incomplete(.unavailable), ["state": "unresolved"])
        case .truncated: (.incomplete(.unavailable), ["state": "truncated"])
        case .bool, .integer, .unsigned, .real, .text, .attributedText, .data, .date, .url, .point, .size, .rect, .color, .path, .textMarker, .textMarkerRange, .range, .element, .list, .record: nil
        }
    }

    var reference: Result<Element, AccessibilityError> { self.element.map(Result.success) ?? .failure(sentinel?.failure ?? .malformed) }

    public func map<Other: Hashable & Sendable, Failure: Error>(_ transform: (Element) throws(Failure) -> Other) throws(Failure) -> AttributeValue<Other> {
        try remapping { element, _ throws(Failure) in .element(id: try transform(element)) }
    }

    public func compactMap<Other: Hashable & Sendable>(_ transform: (Element) -> Other?) -> AttributeValue<Other>? {
        self.element.map { transform($0).map(AttributeValue<Other>.element(id:)) } ?? remapping { element, _ in transform(element).map(AttributeValue<Other>.element(id:)) ?? .malformed }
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
                    value: AttributedText<Other>(
                        value.text, runs: try value.runs.map { run throws(Failure) in AttributedText<Other>.Run(range: run.range, attributes: try fields(run.attributes.stringKeys).textKeys) }))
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
            case .color(let color): .color(value: color)
            case .path(let elements): .path(elements: elements)
            case .textMarker(let bytes): .textMarker(bytes: bytes)
            case .textMarkerRange(let start, let end): .textMarkerRange(start: start, end: end)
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
        try AccessibilityError.require(allowingSingle || self.element == nil, .malformed)
        return try (self.list ?? [self]).map { item throws(AccessibilityError) in try item.reference.get().element }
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
            case .color(let color): color
            case .path(let elements): elements.path
            case .textMarker(let bytes): AXTextMarker.make(bytes.span)
            case .textMarkerRange(let start, let end): AXTextMarkerRange.make(start.span, end.span)
            case .null: kCFNull
            case .real(let number) where number.isFinite: number as NSNumber
            case .date(let date) where date.timeIntervalSinceReferenceDate.isFinite: CFDateCreate(nil, date.timeIntervalSinceReferenceDate)
            case .bool(let flag): flag ? kCFBooleanTrue : kCFBooleanFalse
            case .text(let text): text as CFString
            case .point, .size, .rect, .real, .date, .refused, .malformed, .unresolved, .truncated: nil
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
        case CFStringGetTypeID(): decodedString(unsafe unsafeDowncast(value, to: CFString.self))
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
        case CFAttributedStringGetTypeID():
            decoding.descend(into: value) { AttributedText(unsafe unsafeDowncast(value, to: CFAttributedString.self), decoding: decoding).map(Self.attributedText(value:)) }
        case CGColor.typeID: .color(value: unsafe unsafeDowncast(value, to: CGColor.self))
        case CGPath.typeID: PathElement.elements(of: unsafe unsafeDowncast(value, to: CGPath.self)).map(Self.path(elements:))
        case AXTextMarker.typeID: .textMarker(bytes: unsafe unsafeDowncast(value, to: AXTextMarker.self).bytes)
        case AXTextMarkerRange.typeID: markerRange(unsafe unsafeDowncast(value, to: AXTextMarkerRange.self))
        case AXUIElement.typeID: .element(id: AXElementHandle(unsafe unsafeDowncast(value, to: AXUIElement.self)))
        case AXValue.typeID: unboxed(unsafe unsafeDowncast(value, to: AXValue.self))
        default: (value as? NSRange).flatMap { span(location: $0.location, length: $0.length) } ?? (value as? NSBezierPath).flatMap { PathElement.elements(of: $0.cgPath) }.map(Self.path(elements:))
        }
    }

    private static func markerRange(_ markers: AXTextMarkerRange) -> Self {
        .textMarkerRange(start: AXTextMarkerRangeCopyStartMarker(markers).bytes, end: AXTextMarkerRangeCopyEndMarker(markers).bytes)
    }

    private static func span(location: Int, length: Int) -> Self? { Self.range(location: location, length: length).characterRange.map(Self.characterRange(_:)) }

    private static func decodedString(_ source: CFString) -> Self? {
        let range = CFRange(location: 0, length: CFStringGetLength(source))
        let length = CFStringGetBytes(source, range, CFStringBuiltInEncodings.UTF8.rawValue, 0, false, nil, 0, nil)
        return length == range.length ? .text(value: source as String) : nil
    }

    static func observe(_ value: CFTypeRef) -> AttributeObservation<AXElementHandle> { .init(answer: .success, raw: value) }

    private static func numeric(_ number: NSNumber) -> Self? {
        let native = JSONValue(number)
        return switch native {
        case .bool(let flag): .bool(value: flag)
        case .number(let value) where value.isFinite: .real(value: value)
        case .decimal(let value) where value.exponent < 0: Double(exactly: native).map(Self.real(value:))
        case .integer, .unsignedInteger, .decimal: native.whole(as: Int.self).map(Self.integer(value:)) ?? native.whole(as: UInt.self).map { .unsigned(value: AttributeInteger($0)) }
        case .number, .array, .object, .null, .string: nil
        }
    }

    private static func unboxed(_ boxed: AXValue) -> Self? {
        switch AXValueGetType(boxed) {
        case .cgPoint: boxed.decode(CGPoint.zero, accepting: \.isFinite).map(Self.point(value:))
        case .cgSize: boxed.decode(CGSize.zero, accepting: \.isFinite).map(Self.size(value:))
        case .cgRect: boxed.decode(CGRect.zero) { $0.origin.isFinite && $0.size.isFinite }.map(Self.rect(value:))
        case .cfRange: boxed.decode(CFRange()).flatMap { span(location: $0.location, length: $0.length) }
        case .axError: boxed.decode(AXError.success) { $0 != .success }.map { .refused(error: .known($0)) }
        case .illegal: nil
        @unknown default: nil
        }
    }
}

extension AttributedText<AXElementHandle> {
    fileprivate init?(_ native: CFAttributedString, decoding: AttributeDecoding) {
        let length = CFAttributedStringGetLength(native)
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
                    case .record(let attributes)?: .success(Run(range: offset..<range.upperBound, attributes: attributes.textKeys))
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
        let styled = try CFAttributedStringCreateMutable(nil, 0).required()
        CFAttributedStringReplaceString(styled, CFRange(), text as CFString)
        CFAttributedStringBeginEditing(styled)
        defer { CFAttributedStringEndEditing(styled) }
        try runs.forEach { run throws(AccessibilityError) in
            let fields = try run.attributes.stringKeys.mapValues { value throws(AccessibilityError) in try value.encoded() }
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
    package var frame: CGRect? { self[.position]?.geometry.point.flatMap { origin in self[.size]?.geometry.size.map { CGRect(origin: origin, size: $0) } } ?? self[.frame]?.scalar?[case: \.rect] }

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

package final class AttributeDecoding {
    private static let defaults = AccessibilityClient.Policy()
    package let arrayLimit: Int
    private let depthLimit: Int
    private let itemLimit: Int
    private var remaining: Int
    private var ancestry: Set<ObjectIdentifier> = []
    private(set) var hasCutField = false
    package private(set) var truncated = false

    package init(arrayLimit: Int = .max, depthLimit: Int? = nil, itemLimit: Int? = nil) {
        let policy = ProcessRequests.currentWorker?.policy ?? Self.defaults
        let items = max(0, itemLimit ?? policy.boundedValueItems)
        (self.arrayLimit, self.depthLimit, self.itemLimit, remaining) = (max(0, arrayLimit), max(0, depthLimit ?? policy.valueDepth), items, items)
    }

    func beginField() { (remaining, hasCutField) = (itemLimit, false) }

    func admitsPage() -> Bool { !cut(ancestry.count >= depthLimit) }

    func descend(into container: CFTypeRef, _ read: () -> AttributeValue<AXElementHandle>?) -> AttributeValue<AXElementHandle>? {
        let identity = ObjectIdentifier(container)
        switch ancestry.update(with: identity) {
        case .some: return nil
        case nil:
            defer { ancestry.remove(identity) }
            return cut(ancestry.count > depthLimit) ? .truncated : read()
        }
    }

    func take(_ count: Int, upTo limit: Int = .max, minimum: Int = 0) -> Int {
        let available = min(remaining, limit, count)
        let admitted = available < minimum ? 0 : available
        remaining -= admitted
        cut(admitted < count)
        return admitted
    }

    @discardableResult private func cut(_ isCut: Bool) -> Bool {
        (hasCutField, truncated) = (hasCutField || isCut, truncated || isCut)
        return isCut
    }
}
