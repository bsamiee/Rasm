public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
public import CasePathsCore
public import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct AttributeCodec<Value: Sendable>: Sendable {
    let decode: @Sendable (AttributeValue<Element>, Element) throws(AccessibilityError) -> Value
    let encode: @Sendable (Value, Element) throws(AccessibilityError) -> AttributeValue<Element>

    public init(
        decoding decode: @escaping @Sendable (AttributeValue<Element>, Element) throws(AccessibilityError) -> Value = { _, _ throws(AccessibilityError) in throw .unsupported },
        encoding encode: @escaping @Sendable (Value, Element) throws(AccessibilityError) -> AttributeValue<Element> = { _, _ throws(AccessibilityError) in throw .unsupported }
    ) { (self.decode, self.encode) = (decode, encode) }

    public init(_ decode: @escaping @Sendable (AttributeValue<Element>) -> Value?, encoding encode: @escaping @Sendable (Value) -> AttributeValue<Element>) {
        self.init(decoding: { value, _ throws(AccessibilityError) in try value.required(as: decode) }, encoding: { value, _ in encode(value) })
    }

    public init(case path: CaseKeyPath<AttributeValue<Element>, Value>) {
        let match = AnyCasePath(path)
        self.init({ match.extract(from: $0) }, encoding: { match.embed($0) })
    }

    public static func list<Item: Sendable>(of item: AttributeCodec<Item>) -> Self where Value == [Item] {
        Self(
            decoding: { value, element throws(AccessibilityError) in try value.required(as: { $0[case: \.list] }).map { member throws(AccessibilityError) in try item.decode(member, element) } },
            encoding: { items, element throws(AccessibilityError) in .list(values: try items.map { member throws(AccessibilityError) in try item.encode(member, element) }) })
    }
}

public protocol AttributeCodable: Sendable { static var attributeCodec: AttributeCodec<Self> { get } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AttributeCodec where Value: AttributeCodable { public static var standard: Self { Value.attributeCodec } }

extension AttributeCodec where Value == Int { public static var index: Self { Self(\.index, encoding: { (0..<NSNotFound).contains($0) ? .integer(value: $0) : .malformed }) } }

extension AttributeCodec where Value == Int? { static var offset: Self { Self(decoding: { value, _ throws(AccessibilityError) in try value.offset }) } }

extension AttributeCodable where Self: FixedWidthInteger { public static var attributeCodec: AttributeCodec<Self> { .init({ $0.whole() }, encoding: { AttributeValue(whole: $0) }) } }

extension AttributeCodable where Self: RawRepresentable<String> {
    public static var attributeCodec: AttributeCodec<Self> { .init({ $0[case: \.text].flatMap(Self.init(rawValue:)) }, encoding: { .text(value: $0.rawValue) }) }
}

extension AttributeCodable where Self: RawRepresentable, RawValue: FixedWidthInteger {
    public static var attributeCodec: AttributeCodec<Self> { .init({ $0.whole(as: RawValue.self).flatMap(Self.init(rawValue:)) }, encoding: { AttributeValue(whole: $0.rawValue) }) }
}

// --- [VALUES]

extension Bool: AttributeCodable { public static var attributeCodec: AttributeCodec<Self> { .init(\.flag, encoding: AttributeValue.bool(value:)) } }
extension CGPoint: AttributeCodable { public static var attributeCodec: AttributeCodec<Self> { .init(case: \.point) } }
extension CGRect: AttributeCodable { public static var attributeCodec: AttributeCodec<Self> { .init(case: \.rect) } }
extension CGSize: AttributeCodable { public static var attributeCodec: AttributeCodec<Self> { .init(case: \.size) } }
extension Data: AttributeCodable { public static var attributeCodec: AttributeCodec<Self> { .init(case: \.data) } }
extension Double: AttributeCodable { public static var attributeCodec: AttributeCodec<Self> { .init(\.number, encoding: AttributeValue.real(value:)) } }
extension Int: AttributeCodable {}
extension Range: AttributeCodable where Bound == Int { public static var attributeCodec: AttributeCodec<Self> { .init(\.characterRange, encoding: AttributeValue.characterRange(_:)) } }
extension String: AttributeCodable { public static var attributeCodec: AttributeCodec<Self> { .init(\.string, encoding: AttributeValue.text(value:)) } }
extension UInt16: AttributeCodable {}
extension URL: AttributeCodable { public static var attributeCodec: AttributeCodec<Self> { .init(\.documentURL, encoding: AttributeValue.url(value:)) } }

extension Locale.Language: AttributeCodable {
    public static var attributeCodec: AttributeCodec<Self> {
        .init({ $0[case: \.text].map { Self(identifier: $0) } }, encoding: { .text(value: Locale(languageComponents: Components(language: $0)).identifier(.bcp47)) })
    }
}

// --- [COLLECTIONS]

extension Array: AttributeCodable where Element: AttributeCodable { public static var attributeCodec: AttributeCodec<Self> { .list(of: Element.attributeCodec) } }

extension Dictionary: AttributeCodable where Key == String, Value: AttributeCodable {
    public static var attributeCodec: AttributeCodec<Self> {
        let member = Value.attributeCodec
        return .init(
            decoding: { value, element throws(AccessibilityError) in try value.required(as: { $0[case: \.record] }).mapValues { field throws(AccessibilityError) in try member.decode(field, element) }
            }, encoding: { fields, element throws(AccessibilityError) in .record(fields: try fields.mapValues { field throws(AccessibilityError) in try member.encode(field, element) }) })
    }
}

// --- [ELEMENTS]

extension AttributedText: AttributeCodable where Reference == Element { public static var attributeCodec: AttributeCodec<Self> { .init(case: \.attributedText) } }
extension AttributeValue: AttributeCodable where Element == AccessibilityControl.Element { public static var attributeCodec: AttributeCodec<Self> { .init({ $0 }, encoding: { $0 }) } }
extension Element: AttributeCodable { public static var attributeCodec: AttributeCodec<Self> { .init(case: \.element) } }

// --- [VOCABULARIES]

extension AXMenuItemModifiers: AttributeCodable {}
extension NSAccessibility.OrientationValue: AttributeCodable {}
extension NSAccessibility.Role: AttributeCodable {}
extension NSAccessibility.RulerMarkerTypeValue: AttributeCodable {}
extension NSAccessibility.RulerUnitValue: AttributeCodable {}
extension NSAccessibility.SortDirectionValue: AttributeCodable {}
extension NSAccessibility.Subrole: AttributeCodable {}
extension OpenEnum: AttributeCodable where Known: AttributeCodable, Known.RawValue == String {}
