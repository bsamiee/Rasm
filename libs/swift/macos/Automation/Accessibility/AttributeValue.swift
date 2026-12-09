import AppKit
@unsafe @preconcurrency package import ApplicationServices
package import CasePaths
package import Encoding
package import Foundation
import SPI.HIServices

// --- [TYPES] ---------------------------------------------------------------------------

protocol CoreFoundationType: AnyObject {
    static var typeID: CFTypeID { get }
}

extension CoreFoundationType {
    static func decode(_ value: CFTypeRef) -> Self? { unsafe CFGetTypeID(value) == typeID ? unsafeDowncast(value, to: Self.self) : nil }
}

extension AXUIElement: CoreFoundationType {
    static var typeID: CFTypeID { AXUIElementGetTypeID() }
}

extension AXTextMarker: CoreFoundationType {
    static var typeID: CFTypeID { AXTextMarkerGetTypeID() }
}

extension AXTextMarkerRange: CoreFoundationType {
    static var typeID: CFTypeID { AXTextMarkerRangeGetTypeID() }
}

protocol AXValueContent {
    static var valueType: AXValueType { get }
}

extension CGPoint: AXValueContent {
    static var valueType: AXValueType { .cgPoint }
}

extension CGSize: AXValueContent {
    static var valueType: AXValueType { .cgSize }
}

extension CGRect: AXValueContent {
    static var valueType: AXValueType { .cgRect }
}

extension CFRange: AXValueContent {
    static var valueType: AXValueType { .cfRange }
}

extension AXError: AXValueContent {
    static var valueType: AXValueType { .axError }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

let messagingTimeout: Duration = .seconds(1)
let numberFormat: FloatingPointFormatStyle<Double> = FloatingPointFormatStyle(locale: Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.significantDigits(1...17))

extension NSAccessibility.Attribute {
    static let valueIncrement = Self(rawValue: kAXValueIncrementAttribute)
    static let selectedTextMarkerRange = Self(rawValue: kAXSelectedTextMarkerRangeAttribute)
    static let ariaCurrent = Self(rawValue: kAXARIACurrentAttribute)
    static let ariaRowCount = Self(rawValue: kAXARIARowCountAttribute)
    static let ariaPosInSet = Self(rawValue: kAXARIAPosInSetAttribute)
    static let ariaSetSize = Self(rawValue: kAXARIASetSizeAttribute)
    static let domIdentifier = Self(rawValue: kAXDOMIdentifierAttribute)
    static let invalid = Self(rawValue: kAXInvalidAttribute)
    static let loaded = Self(rawValue: kAXLoadedAttribute)
    static let loadingProgress = Self(rawValue: kAXLoadingProgressAttribute)
    static let menuItemCmdChar = Self(rawValue: kAXMenuItemCmdCharAttribute)
    static let menuItemCmdGlyph = Self(rawValue: kAXMenuItemCmdGlyphAttribute)
    static let menuItemCmdModifiers = Self(rawValue: kAXMenuItemCmdModifiersAttribute)
    static let menuItemCmdVirtualKey = Self(rawValue: kAXMenuItemCmdVirtualKeyAttribute)
    static let menuItemMarkChar = Self(rawValue: kAXMenuItemMarkCharAttribute)
    static let menuItemPrimaryUIElement = Self(rawValue: kAXMenuItemPrimaryUIElementAttribute)
    static let valueWraps = Self(rawValue: kAXValueWrapsAttribute)
    static let manualAccessibility = Self(rawValue: kAXManualAccessibilityAttribute)
    static let chromeAXNodeId = Self(rawValue: kAXChromeAXNodeIdAttribute)
    static let attributedDescription = Self(rawValue: kAXAttributedDescriptionAttribute)
    static let language = Self(rawValue: kAXLanguageAttribute)
    static let editableAncestor = Self(rawValue: kAXEditableAncestorAttribute)
    static let hasPopup = Self(rawValue: kAXHasPopupAttribute)
}

extension NSAccessibility.Role {
    static let dateField = Self(rawValue: kAXDateFieldRole)
    static let timeField = Self(rawValue: kAXTimeFieldRole)
}

extension NSAccessibility.Subrole {
    static let applicationAlertDialog = Self(rawValue: kAXApplicationAlertDialogSubrole)
    static let applicationDialog = Self(rawValue: kAXApplicationDialogSubrole)
}

extension NSAccessibility.Notification {
    static let menuOpened = Self(rawValue: kAXMenuOpenedNotification)
    static let menuClosed = Self(rawValue: kAXMenuClosedNotification)
    static let menuItemSelected = Self(rawValue: kAXMenuItemSelectedNotification)
    static let elementBusyChanged = Self(rawValue: kAXElementBusyChangedNotification)
    static let layoutComplete = Self(rawValue: kAXLayoutCompleteNotification)
    static let loadComplete = Self(rawValue: kAXLoadCompleteNotification)
}

extension NSAccessibility.ParameterizedAttribute {
    static let textMarkerRangeForUIElement = Self(rawValue: kAXTextMarkerRangeForUIElementParameterizedAttribute)
    static let indexForTextMarker = Self(rawValue: kAXIndexForTextMarkerParameterizedAttribute)
    static let textMarkerForIndex = Self(rawValue: kAXTextMarkerForIndexParameterizedAttribute)
    static let attributedStringForTextMarkerRange = Self(rawValue: kAXAttributedStringForTextMarkerRangeParameterizedAttribute)
    static let selectTextWithCriteria = Self(rawValue: kAXSelectTextWithCriteriaParameterizedAttribute)
}

// --- [MODELS] --------------------------------------------------------------------------

@CasePathable
@dynamicMemberLookup
package enum AttributeValue: Encodable, Hashable, Sendable {
    package enum Scalar: Codable, Hashable, Sendable {
        case bool(Bool)
        case number(Double)
        case text(String)
        case date(Date)
        case rect(CGRect)

        package init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            self =
                try value.decodeIfMatching(Bool.self).map(Self.bool) ?? value.decodeIfMatching(Double.self).map(Self.number) ?? value.decodeIfMatching(CGRect.self).map(Self.rect)
                ?? .text(value.decode(String.self))
        }

        package func encode(to encoder: any Encoder) throws {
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

    private enum CodingKeys: CodingKey {
        case value, red, green, blue, alpha, location, length, id, values, fields, error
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
    case element(id: Int)
    case list(values: [Self])
    case record(fields: [String: Self])
    case refused(error: Lenient<AXError>)

    package func encode(to encoder: any Encoder) throws {
        switch self {
            case .bool(let value):
                var fields = try encoder.encodeTag("bool", keyedBy: CodingKeys.self)
                try fields.encode(value, forKey: .value)
            case .integer(let value):
                var fields = try encoder.encodeTag("integer", keyedBy: CodingKeys.self)
                try fields.encode(value, forKey: .value)
            case .real(let value):
                var fields = try encoder.encodeTag("real", keyedBy: CodingKeys.self)
                try fields.encode(value, forKey: .value)
            case .text(let value):
                var fields = try encoder.encodeTag("text", keyedBy: CodingKeys.self)
                try fields.encode(value, forKey: .value)
            case .date(let value):
                var fields = try encoder.encodeTag("date", keyedBy: CodingKeys.self)
                try fields.encode(value, forKey: .value)
            case .url(let value):
                var fields = try encoder.encodeTag("url", keyedBy: CodingKeys.self)
                try fields.encode(value, forKey: .value)
            case .point(let value):
                var fields = try encoder.encodeTag("point", keyedBy: CodingKeys.self)
                try fields.encode(value, forKey: .value)
            case .size(let value):
                var fields = try encoder.encodeTag("size", keyedBy: CodingKeys.self)
                try fields.encode(value, forKey: .value)
            case .rect(let value):
                var fields = try encoder.encodeTag("rect", keyedBy: CodingKeys.self)
                try fields.encode(value, forKey: .value)
            case .color(let red, let green, let blue, let alpha):
                var fields = try encoder.encodeTag("color", keyedBy: CodingKeys.self)
                try fields.encode(red, forKey: .red)
                try fields.encode(green, forKey: .green)
                try fields.encode(blue, forKey: .blue)
                try fields.encode(alpha, forKey: .alpha)
            case .range(let location, let length):
                var fields = try encoder.encodeTag("range", keyedBy: CodingKeys.self)
                try fields.encode(location, forKey: .location)
                try fields.encode(length, forKey: .length)
            case .element(let id):
                var fields = try encoder.encodeTag("element", keyedBy: CodingKeys.self)
                try fields.encode(id, forKey: .id)
            case .list(let values):
                var fields = try encoder.encodeTag("list", keyedBy: CodingKeys.self)
                try fields.encode(values, forKey: .values)
            case .record(let values):
                var fields = try encoder.encodeTag("record", keyedBy: CodingKeys.self)
                try fields.encode(values, forKey: .fields)
            case .refused(let error):
                var fields = try encoder.encodeTag("refused", keyedBy: CodingKeys.self)
                try fields.encode(error, forKey: .error)
        }
    }

    var number: Double? { self.integer.map(Double.init) ?? self.real }

    var elements: [Int] { self.list?.compactMap(\.element) ?? self.element.map { id in [id] } ?? [] }

    func referring(to refs: [Int: Int]) -> Self? {
        switch self {
            case .element(let id): refs[id].map { (ref: Int) -> Self in .element(id: ref) }
            case .list(let values): .list(values: values.compactMap { (value: Self) -> Self? in value.referring(to: refs) })
            case .record(let fields): .record(fields: fields.compactMapValues { (value: Self) -> Self? in value.referring(to: refs) })
            case .bool, .integer, .real, .text, .date, .url, .point, .size, .rect, .color, .range, .refused: self
        }
    }

    var scalar: Scalar? {
        switch self {
            case .bool(let flag): .bool(flag)
            case .integer(let number): .number(Double(number))
            case .real(let number): .number(number)
            case .text(let text): .text(text)
            case .url(let url): .text(url.absoluteString)
            case .date(let date): .date(date)
            case .point, .size, .rect, .color, .range, .element, .list, .record, .refused: nil
        }
    }
}

struct Element: Hashable, Sendable {
    let id: Int
    var values: [NSAccessibility.Attribute: AttributeValue]
    let actions: [NSAccessibility.Action]
    var window: CGWindowID?
    let descriptions: [NSAccessibility.Action: String]
    let settable: Bool?
    let rows: Int?
    var recognized: RecognizedText?

    func text(_ attribute: NSAccessibility.Attribute) -> String? { values[attribute]?.text.flatMap { text in text.isEmpty ? nil : text } }

    var role: NSAccessibility.Role? { text(.role).map(NSAccessibility.Role.init(rawValue:)) }

    var subrole: NSAccessibility.Subrole? { text(.subrole).map(NSAccessibility.Subrole.init(rawValue:)) }

    var frame: CGRect? { values.frame }

    var activation: CGPoint? { values[.activationPoint]?.point }

    var opensPopup: Bool {
        switch (role, values[.hasPopup]) {
            case (.some(.menuBarItem), _), (.some(.popUpButton), _), (.some(.menuButton), _), (_, .some(.bool(value: true))): true
            case (_, _): false
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXValue {
    static func encode<Content: AXValueContent & BitwiseCopyable>(_ content: Content) -> AXValue? {
        var structure = content
        return unsafe AXValueCreate(Content.valueType, &structure)
    }

    func decode<Content: AXValueContent & BitwiseCopyable>(_ zero: Content) -> Content? {
        var content = zero
        return unsafe AXValueGetValue(self, Content.valueType, &content) ? content : nil
    }
}

extension [NSAccessibility.Attribute: AttributeValue] {
    var frame: CGRect? { self[.position]?.point.flatMap { origin in self[.size]?.size.map { size in CGRect(origin: origin, size: size) } } }
}

extension AttributeValue {
    init?(_ value: CFTypeRef, interning intern: (AXUIElement) -> Int?) {
        switch CFGetTypeID(value) {
            case CFBooleanGetTypeID(): self = .bool(value: CFBooleanGetValue(unsafe unsafeDowncast(value, to: CFBoolean.self)))
            case CFNumberGetTypeID():
                let number = unsafe unsafeDowncast(value, to: CFNumber.self)
                self = CFNumberIsFloatType(number) ? .real(value: (number as NSNumber).doubleValue) : .integer(value: (number as NSNumber).intValue)
            case CFStringGetTypeID(): self = .text(value: unsafe unsafeDowncast(value, to: CFString.self) as String)
            case CFAttributedStringGetTypeID(): self = .text(value: CFAttributedStringGetString(unsafe unsafeDowncast(value, to: CFAttributedString.self)) as String)
            case CFDateGetTypeID(): self = .date(value: unsafe unsafeDowncast(value, to: CFDate.self) as Date)
            case CFURLGetTypeID(): self = .url(value: unsafe unsafeDowncast(value, to: CFURL.self) as URL)
            case CFArrayGetTypeID():
                guard let items = value as? [AnyObject] else { return nil }
                self = .list(values: items.compactMap { item in Self(item, interning: intern) })
            case CFDictionaryGetTypeID():
                guard let fields = value as? [String: AnyObject] else { return nil }
                self = .record(fields: fields.compactMapValues { field in Self(field, interning: intern) })
            case CGColor.typeID:
                let color = unsafe unsafeDowncast(value, to: CGColor.self)
                guard let space = CGColorSpace(name: CGColorSpace.sRGB), let parts = color.converted(to: space, intent: .defaultIntent, options: nil)?.components, parts.count == 4 else { return nil }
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
                            boxed.decode(AXError.success).flatMap { (error: AXError) -> Self? in
                                [AXError.noValue, .attributeUnsupported].contains(error) ? nil : .refused(error: Lenient(rawValue: error.rawValue))
                            }
                        case .illegal: nil
                        @unknown default: nil
                    }
                guard let decoded else { return nil }
                self = decoded
            default: return nil
        }
    }
}

extension AttributeValue.Scalar: CustomStringConvertible {
    package var description: String {
        switch self {
            case .bool(let flag): String(flag)
            case .number(let number): number.formatted(numberFormat)
            case .text(let text): text.debugDescription
            case .date(let date): date.formatted(.iso8601)
            case .rect(let frame): "[[\(SIMD2<Double>(frame.minX, frame.minY).coordinates)], [\(SIMD2<Double>(frame.width, frame.height).coordinates)]]"
        }
    }

    var number: Double? {
        switch self {
            case .number(let number): number
            case .text(let text): Double(text.trimmingCharacters(in: .whitespaces))
            case .bool, .date, .rect: nil
        }
    }

    var text: String? {
        switch self {
            case .text(let text): text
            case .number(let number): number.formatted(numberFormat)
            case .bool, .date, .rect: nil
        }
    }

    var accessibility: Any? {
        switch self {
            case .bool(let flag): flag as NSNumber
            case .number(let number): number as NSNumber
            case .text(let text): text as NSString
            case .date(let date): date
            case .rect(let frame): AXValue.encode(frame)
        }
    }
}
