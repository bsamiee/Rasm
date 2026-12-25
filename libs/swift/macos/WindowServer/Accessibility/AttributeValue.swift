@unsafe @preconcurrency public import ApplicationServices.HIServices
public import CasePaths
@unsafe @preconcurrency public import CoreFoundation
internal import CoreGraphics
internal import Desktop
public import Encoding
public import Foundation
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup @TaggedEncodable public enum AttributeValue: Hashable, Sendable {
    public enum Scalar: Codable, CustomStringConvertible, Hashable, Sendable {
        case bool(Bool)
        case number(Double)
        case text(String)
        case date(Date)
        case rect(CGRect)

        private static let numberFormat = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.significantDigits(1...17))

        public init(from decoder: any Decoder) throws(any Error) {
            let value = try decoder.singleValueContainer()
            self =
                try value.decodeIfMatching(Bool.self).map(Self.bool) ?? value.decodeIfMatching(Double.self).map(Self.number) ?? value.decodeIfMatching(CGRect.self).map(Self.rect)
                ?? value.decodeIfMatching(Date.self).map(Self.date) ?? .text(value.decode(String.self))
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var value = encoder.singleValueContainer()
            switch self {
            case .bool(let flag): try value.encode(flag)
            case .number(let number): try value.encode(number)
            case .text(let text): try value.encode(text)
            case .date(let date): try value.encode(date)
            case .rect(let frame): try value.encode(frame)
            }
        }

        public var description: String {
            switch self {
            case .bool(let flag): String(flag)
            case .number(let number): number.formatted(Self.numberFormat)
            case .text(let text): text.debugDescription
            case .date(let date): date.formatted(.iso8601)
            case .rect(let frame): "[[\(Self.number(frame.minX)), \(Self.number(frame.minY))], [\(Self.number(frame.width)), \(Self.number(frame.height))]]"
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
            case .number: description
            case .bool, .date, .rect: nil
            }
        }

        public var accessibility: CFTypeRef? {
            switch self {
            case .bool(let flag): flag as NSNumber
            case .number(let number): number as NSNumber
            case .text(let text): text as CFString
            case .date(let date): date as AnyObject
            case .rect(let frame): AXValue.encode(frame)
            }
        }
    }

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
    case element(id: AccessibilityElement.ID)
    case list(values: [Self])
    case record(fields: [String: Self])
    case refused(error: OpenEnum<AXError>)

    // --- [PROJECTIONS]

    public var number: Double? {
        switch scalar {
        case .number(let number)?: number
        case .bool?, .text?, .date?, .rect?, nil: nil
        }
    }

    public var index: Int? {
        let position = self.integer ?? self.real.flatMap(Int.init(exactly:))
        return position.flatMap { (0..<NSNotFound).contains($0) ? $0 : nil }
    }

    public var elements: [AccessibilityElement.ID] {
        switch self {
        case .list(let values): values.compactMap(\.element)
        case .element(let id): [id]
        case .bool, .integer, .real, .text, .date, .url, .point, .size, .rect, .color, .range, .record, .refused: []
        }
    }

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

    public var accessibility: CFTypeRef? {
        switch self {
        case .integer(let number): return number as NSNumber
        case .url(let url): return url as CFURL
        case .point(let point): return AXValue.encode(point)
        case .size(let size): return AXValue.encode(size)
        case .range(let location, let length): return AXValue.encode(CFRange(location: location, length: length))
        case .list(let values):
            let encoded = values.compactMap(\.accessibility)
            return encoded.count == values.count ? encoded as CFArray : nil
        case .bool, .real, .text, .date, .rect: return scalar?.accessibility
        case .color, .element, .record, .refused: return nil
        }
    }

    public func referring(to refs: [AccessibilityElement.ID: Int]) -> Self? {
        switch self {
        case .element(let id): refs[id].map { ref in .element(id: AccessibilityElement.ID(rawValue: ref)) }
        case .list(let values): .list(values: values.compactMap { value in value.referring(to: refs) })
        case .record(let fields): .record(fields: fields.compactMapValues { value in value.referring(to: refs) })
        case .bool, .integer, .real, .text, .date, .url, .point, .size, .rect, .color, .range, .refused: self
        }
    }

    // --- [DECODING]

    static func observe(_ value: CFTypeRef, interning intern: (AXUIElement) -> AccessibilityElement.ID?) -> AccessibilityElement.Observation {
        let type = CFGetTypeID(value)
        let boxed = type == AXValueGetTypeID() ? unsafe unsafeDowncast(value, to: AXValue.self) : nil
        return switch (type, boxed.map(AXValueGetType)) {
        case (CFNullGetTypeID(), _): .unanswered
        case (_, .axError): boxed?.decode(AXError.success).map(AccessibilityElement.Observation.refused) ?? .malformed
        default: decode(value, interning: intern).map(AccessibilityElement.Observation.value) ?? .malformed
        }
    }

    public static func decode(_ value: CFTypeRef, interning intern: (AXUIElement) -> AccessibilityElement.ID? = { _ in nil }) -> Self? {
        switch CFGetTypeID(value) {
        case CFBooleanGetTypeID(): .bool(value: CFBooleanGetValue(unsafe unsafeDowncast(value, to: CFBoolean.self)))
        case CFNumberGetTypeID(): (value as? NSNumber).flatMap(numeric)
        case CFStringGetTypeID(): .text(value: unsafe unsafeDowncast(value, to: CFString.self) as String)
        case CFAttributedStringGetTypeID(): .text(value: CFAttributedStringGetString(unsafe unsafeDowncast(value, to: CFAttributedString.self)) as String)
        case CFDateGetTypeID(): .date(value: unsafe unsafeDowncast(value, to: CFDate.self) as Date)
        case CFURLGetTypeID(): .url(value: unsafe unsafeDowncast(value, to: CFURL.self) as URL)
        case CFArrayGetTypeID(): (value as? [AnyObject]).map { items in .list(values: items.compactMap { item in decode(item, interning: intern) }) }
        case CFDictionaryGetTypeID(): (value as? [String: AnyObject]).map { fields in .record(fields: fields.compactMapValues { field in decode(field, interning: intern) }) }
        case CGColor.typeID:
            CGColorSpace(name: CGColorSpace.sRGB).flatMap { space in unsafe unsafeDowncast(value, to: CGColor.self).converted(to: space, intent: .defaultIntent, options: nil)?.components }.flatMap {
                (parts: [CGFloat]) -> Self? in parts.count == 4 && parts.allSatisfy(\.isFinite) ? .color(red: parts[0], green: parts[1], blue: parts[2], alpha: parts[3]) : nil
            }
        case AXUIElement.typeID: intern(unsafe unsafeDowncast(value, to: AXUIElement.self)).map(Self.element(id:))
        case AXValueGetTypeID(): unboxed(unsafe unsafeDowncast(value, to: AXValue.self))
        default: nil
        }
    }

    private static func numeric(_ number: NSNumber) -> Self? {
        switch (CFNumberIsFloatType(number as CFNumber), number.doubleValue) {
        case (false, _): .integer(value: number.intValue)
        case (true, let real) where real.isFinite: .real(value: real)
        case (true, _): nil
        }
    }

    private static func unboxed(_ boxed: AXValue) -> Self? {
        switch AXValueGetType(boxed) {
        case .cgPoint: boxed.decode(CGPoint.zero).flatMap { point in point.isFinite ? .point(value: point) : nil }
        case .cgSize: boxed.decode(CGSize.zero).flatMap { size in size.isFinite ? .size(value: size) : nil }
        case .cgRect: boxed.decode(CGRect.zero).flatMap { frame in frame.origin.isFinite && frame.size.isFinite ? .rect(value: frame) : nil }
        case .cfRange:
            boxed.decode(CFRange()).flatMap { range in
                range.location >= 0 && range.location != NSNotFound && range.length >= 0 && !range.location.addingReportingOverflow(range.length).overflow
                    ? .range(location: range.location, length: range.length) : nil
            }
        case .axError: boxed.decode(AXError.success).flatMap { error in error.isAbsent ? nil : .refused(error: .known(error)) }
        case .illegal: nil
        @unknown default: nil
        }
    }
}
