public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
public import CasePaths
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Encoding
public import Foundation

// --- [CONSTANTS] -----------------------------------------------------------------------

private let scalarNumberFormat: FloatingPointFormatStyle<Double> = FloatingPointFormatStyle(locale: Locale(identifier: "en_US_POSIX"))
    .grouping(.never)
    .precision(.significantDigits(1...17))

// --- [MODELS] --------------------------------------------------------------------------

@CasePathable
@dynamicMemberLookup
@TaggedEncodable
public enum AttributeValue: Hashable, Sendable {
    // --- [SCALAR]

    public enum Scalar: Codable, Hashable, Sendable {
        case bool(Bool)
        case number(Double)
        case text(String)
        case date(Date)
        case rect(CGRect)

        public init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            self =
                try value.decodeIfMatching(Bool.self).map(Self.bool)
                ?? value.decodeIfMatching(Double.self).map(Self.number)
                ?? value.decodeIfMatching(CGRect.self).map(Self.rect)
                ?? (try? value.decode(Date.self)).map(Self.date)
                ?? .text(value.decode(String.self))
        }

        public func encode(to encoder: any Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
                case .bool(let flag): try value.encode(flag)
                case .number(let number): try value.encode(number)
                case .text(let text): try value.encode(text)
                case .date(let date): try value.encode(date)
                case .rect(let frame): try value.encode(frame)
            }
        }
    }

    // --- [CASES]

    case bool(value: Bool)
    case integer(value: Int)
    case real(value: Double)
    case text(value: String)
    case date(value: Date)
    case url(value: URL)
    case point(value: CGPoint)
    case size(value: CGSize)
    case rect(value: CGRect)
    case color(red: Double, green: Double, blue: Double, alpha: Double)
    case range(location: Int, length: Int)
    case element(id: Int)
    case list(values: [Self])
    case record(fields: [String: Self])
    case refused(error: Lenient<AXError>)

    // --- [PROJECTIONS]

    public var number: Double? { integer.map(Double.init) ?? real }

    public var elements: [Int] { list?.compactMap(\.element) ?? element.map { id in [id] } ?? [] }

    public var scalar: Scalar? {
        switch self {
            case .bool(let flag): .bool(flag)
            case .integer(let number): .number(Double(number))
            case .real(let number): .number(number)
            case .text(let text): .text(text)
            case .url(let url): .text(url.absoluteString)
            case .date(let date): .date(date)
            case .rect(let frame): .rect(frame)
            case .point, .size, .color, .range, .element, .list, .record, .refused: nil
        }
    }

    public func referring(to refs: [Int: Int]) -> Self? {
        switch self {
            case .element(let id): refs[id].map { ref in .element(id: ref) }
            case .list(let values): .list(values: values.compactMap { value in value.referring(to: refs) })
            case .record(let fields): .record(fields: fields.compactMapValues { value in value.referring(to: refs) })
            case .bool, .integer, .real, .text, .date, .url, .point, .size, .rect, .color, .range, .refused: self
        }
    }
}

public struct AccessibilityElement: Hashable, Sendable {
    // --- [PROPERTIES]

    public let id: Int
    public var values: [NSAccessibility.Attribute: AttributeValue]
    public let actions: [NSAccessibility.Action]
    public var window: CGWindowID?
    public let descriptions: [NSAccessibility.Action: String]
    public let settable: Bool?
    public let rows: Int?

    public init(
        id: Int,
        values: [NSAccessibility.Attribute: AttributeValue] = [:],
        actions: [NSAccessibility.Action] = [],
        window: CGWindowID? = nil,
        descriptions: [NSAccessibility.Action: String] = [:],
        settable: Bool? = nil,
        rows: Int? = nil,
    ) {
        self.id = id
        self.values = values
        self.actions = actions
        self.window = window
        self.descriptions = descriptions
        self.settable = settable
        self.rows = rows
    }

    // --- [QUERIES]

    public func text(_ attribute: NSAccessibility.Attribute) -> String? {
        values[attribute]?.text.flatMap { text in text.isEmpty ? nil : text }
    }

    public var role: NSAccessibility.Role? {
        text(.role).map(NSAccessibility.Role.init(rawValue:))
    }

    public var subrole: NSAccessibility.Subrole? {
        text(.subrole).map(NSAccessibility.Subrole.init(rawValue:))
    }

    public var frame: CGRect? {
        values.frame
    }

    public var activation: CGPoint? {
        values[.activationPoint]?.point
    }

    public var children: [Int] {
        values[.children]?.elements ?? []
    }

    public var opensPopup: Bool {
        switch (role, values[.hasPopup]) {
            case (.some(.menuBarItem), _), (.some(.popUpButton), _), (.some(.menuButton), _), (_, .some(.bool(value: true))): true
            case (_, _): false
        }
    }

    // --- [FACTORY]

    public static func assemble(root: Self, children: [Self] = []) -> [Int: Self] {
        let all = [root] + children
        return Dictionary(all.map { element in (element.id, element) }) { first, _ in first }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [NSAccessibility.Attribute: AttributeValue] {
    public var frame: CGRect? {
        self[.position]?.point.flatMap { origin in
            self[.size]?.size.map { size in CGRect(origin: origin, size: size) }
        }
    }
}

extension AttributeValue {
    public init?(_ value: CFTypeRef, interning intern: (AXUIElement) -> Int?) {
        switch CFGetTypeID(value) {
            case CFBooleanGetTypeID():
                self = .bool(value: CFBooleanGetValue(unsafe unsafeDowncast(value, to: CFBoolean.self)))
            case CFNumberGetTypeID():
                let number = unsafe unsafeDowncast(value, to: CFNumber.self)
                self = CFNumberIsFloatType(number) ? .real(value: (number as NSNumber).doubleValue) : .integer(value: (number as NSNumber).intValue)
            case CFStringGetTypeID():
                self = .text(value: unsafe unsafeDowncast(value, to: CFString.self) as String)
            case CFAttributedStringGetTypeID():
                self = .text(value: CFAttributedStringGetString(unsafe unsafeDowncast(value, to: CFAttributedString.self)) as String)
            case CFDateGetTypeID():
                self = .date(value: unsafe unsafeDowncast(value, to: CFDate.self) as Date)
            case CFURLGetTypeID():
                self = .url(value: unsafe unsafeDowncast(value, to: CFURL.self) as URL)
            case CFArrayGetTypeID():
                guard let items = value as? [AnyObject] else { return nil }
                self = .list(values: items.compactMap { item in Self(item, interning: intern) })
            case CFDictionaryGetTypeID():
                guard let fields = value as? [String: AnyObject] else { return nil }
                self = .record(fields: fields.compactMapValues { field in Self(field, interning: intern) })
            case CGColor.typeID:
                let color = unsafe unsafeDowncast(value, to: CGColor.self)
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                    let parts = color.converted(to: space, intent: .defaultIntent, options: nil)?.components,
                    parts.count == 4
                else { return nil }
                self = .color(red: parts[0], green: parts[1], blue: parts[2], alpha: parts[3])
            case AXUIElement.typeID:
                guard let id = intern(unsafe unsafeDowncast(value, to: AXUIElement.self)) else { return nil }
                self = .element(id: id)
            case AXValueGetTypeID():
                let boxed = unsafe unsafeDowncast(value, to: AXValue.self)
                let decoded: Self? =
                    switch AXValueGetType(boxed) {
                        case .cgPoint: boxed.decode(CGPoint.zero).map { point in .point(value: point) }
                        case .cgSize: boxed.decode(CGSize.zero).map { size in .size(value: size) }
                        case .cgRect: boxed.decode(CGRect.zero).map { rect in .rect(value: rect) }
                        case .cfRange: boxed.decode(CFRange()).map { range in .range(location: range.location, length: range.length) }
                        case .axError:
                            boxed.decode(AXError.success).flatMap { error in
                                [AXError.noValue, .attributeUnsupported].contains(error) ? nil : .refused(error: Lenient(rawValue: error.rawValue))
                            }
                        case .illegal: nil
                        @unknown default: nil
                    }
                guard let decoded else { return nil }
                self = decoded
            default:
                return nil
        }
    }
}

extension AttributeValue.Scalar: CustomStringConvertible {
    public var description: String {
        switch self {
            case .bool(let flag): String(flag)
            case .number(let number): number.formatted(scalarNumberFormat)
            case .text(let text): text.debugDescription
            case .date(let date): date.formatted(.iso8601)
            case .rect(let frame):
                "[[\(frame.minX.formatted(scalarNumberFormat)), \(frame.minY.formatted(scalarNumberFormat))], [\(frame.width.formatted(scalarNumberFormat)), \(frame.height.formatted(scalarNumberFormat))]]"
        }
    }

    public var number: Double? {
        switch self {
            case .number(let number): number
            case .text(let text): Double(text.trimmingCharacters(in: .whitespaces))
            case .bool, .date, .rect: nil
        }
    }

    public var text: String? {
        switch self {
            case .text(let text): text
            case .number(let number): number.formatted(scalarNumberFormat)
            case .bool, .date, .rect: nil
        }
    }

    public var accessibility: Any? {
        switch self {
            case .bool(let flag): flag as NSNumber
            case .number(let number): number as NSNumber
            case .text(let text): text as NSString
            case .date(let date): date
            case .rect(let frame): AXValue.encode(frame)
        }
    }
}
