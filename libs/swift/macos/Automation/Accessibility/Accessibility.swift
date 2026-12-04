import AppKit
@unsafe @preconcurrency package import ApplicationServices
import CAutomation
import CDarwin
package import CasePaths
package import Encoding
package import Foundation

// --- [CONSTANTS] -----------------------------------------------------------------------

let messagingTimeout: Duration = .seconds(1)
let numberFormat: FloatingPointFormatStyle<Double> = FloatingPointFormatStyle(locale: Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.significantDigits(1...17))
private let nameAttributes: [NSAccessibility.Attribute] = [.roleDescription, .role, .title, .description]

extension NSAccessibility.Attribute {
    static let valueIncrement = Self(rawValue: kAXValueIncrementAttribute)
    static let selectedTextMarkerRange = Self(rawValue: kAXSelectedTextMarkerRangeAttribute)
    static let ariaCurrent = Self(rawValue: kAXARIACurrentAttribute)
    static let ariaRowCount = Self(rawValue: kAXARIARowCountAttribute)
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
    static let manualAccessibility: Self = manualAccessibilityAttribute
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
    static let selectTextWithCriteria: Self = selectTextWithCriteriaParameterizedAttribute
}

// --- [MODELS] --------------------------------------------------------------------------

@CasePathable
@dynamicMemberLookup
package enum AttributeValue: CaseTagged, Hashable, Sendable {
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

    var number: Double? { self.integer.map(Double.init) ?? self.real }

    var elements: [Int] { self.list?.compactMap(\.element) ?? self.element.map { id in [id] } ?? [] }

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
    var descriptions: [NSAccessibility.Action: String] = [:]
    var settable: Bool?
    var rows: Int?
    var recognized: RecognizedText?

    func text(_ attribute: NSAccessibility.Attribute) -> String? { values[attribute]?.text.flatMap { text in text.isEmpty ? nil : text } }

    var role: NSAccessibility.Role? { text(.role).map(NSAccessibility.Role.init(rawValue:)) }

    var subrole: NSAccessibility.Subrole? { text(.subrole).map(NSAccessibility.Subrole.init(rawValue:)) }

    var frame: CGRect? { values.frame }

    var activation: CGPoint? { values[.activationPoint]?.point }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [NSAccessibility.Attribute: AttributeValue] {
    var frame: CGRect? { self[.position]?.point.flatMap { origin in self[.size]?.size.map { size in CGRect(origin: origin, size: size) } } }
}

extension AttributeValue {
    init?(_ value: Any, interning intern: (AXUIElement) -> Int) {
        let object = value as AnyObject
        let decoded: Self? =
            switch CFGetTypeID(object) {
                case CFBooleanGetTypeID(): (object as? Bool).map(Self.bool(value:))
                case CFNumberGetTypeID():
                    (object as? NSNumber).map { number in CFNumberIsFloatType(number as CFNumber) ? .real(value: number.doubleValue) : .integer(value: number.intValue) }
                case CFStringGetTypeID(): (object as? String).map(Self.text(value:))
                case CFAttributedStringGetTypeID(): (object as? NSAttributedString).map { text in .text(value: text.string) }
                case CFDateGetTypeID(): (object as? Date).map(Self.date(value:))
                case CFURLGetTypeID(): (object as? URL).map(Self.url(value:))
                case CFArrayGetTypeID(): (object as? [Any]).map { items in .list(values: items.compactMap { item in Self(item, interning: intern) }) }
                case CFDictionaryGetTypeID(): (object as? [String: Any]).map { fields in .record(fields: fields.compactMapValues { field in Self(field, interning: intern) }) }
                case CGColor.typeID:
                    CGColorSpace(name: CGColorSpace.sRGB).flatMap { (space: CGColorSpace) -> [CGFloat]? in
                        castCGColor(object)?.converted(to: space, intent: .defaultIntent, options: nil)?.components
                    }
                    .flatMap { (parts: [CGFloat]) -> Self? in parts.count == 4 ? .color(red: parts[0], green: parts[1], blue: parts[2], alpha: parts[3]) : nil }
                case AXUIElementGetTypeID(): castAXUIElement(object).map { element in .element(id: intern(element)) }
                case AXValueGetTypeID(): castAXValue(object).flatMap(Self.init)
                default: nil
            }
        guard let decoded else { return nil }
        self = decoded
    }

    init?(_ boxed: AXValue) {
        let decoded = axDecodeValue(boxed)
        let value: Self? =
            switch decoded.type {
                case .cgPoint: .point(value: decoded.point)
                case .cgSize: .size(value: decoded.size)
                case .cgRect: .rect(value: decoded.rect)
                case .cfRange: .range(location: decoded.range.location, length: decoded.range.length)
                case .axError: ![.noValue, .attributeUnsupported].contains(decoded.error) ? .refused(error: Lenient(rawValue: decoded.error.rawValue)) : nil
                case .illegal: nil
                @unknown default: nil
            }
        guard let value else { return nil }
        self = value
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
            case .rect(let frame): axValue(rect: frame)
        }
    }
}

extension AXUIElement {
    // --- [IDENTITY]

    var process: pid_t? {
        let result = axPID(of: self)
        return result.error == .success ? result.pid : nil
    }

    var actualProcess: pid_t? {
        let result = axActualPID(of: self)
        return result.error == .success ? result.pid : nil
    }

    var drawingWindow: CGWindowID? {
        let result = axWindowNumber(of: self)
        return result.error == .success ? result.window : nil
    }

    var window: CGWindowID? {
        drawingWindow.map(resolveWindow(drawing:))
    }

    private func resolveWindow(drawing number: CGWindowID) -> CGWindowID {
        guard let process, let answering = actualProcess else { return number }
        let served: pid_t = answering == process ? processResponsiblePID(process) : process
        guard served != answering else { return number }
        return InstanceState.Window.all(.optionAll, of: served, options: [.remote]).first { row in row.remote == number }?.number ?? number
    }

    // --- [READS]

    func rawAttribute(_ attribute: NSAccessibility.Attribute) -> (error: AXError, value: Any?) {
        var found: Any?
        let error = axCopyAttribute(self, attribute: attribute) { value in found = value }
        return (error, found)
    }

    func attributes(_ requested: [NSAccessibility.Attribute], interning intern: (AXUIElement) -> Int = { _ in 0 }) -> (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue]) {
        var values: [NSAccessibility.Attribute: AttributeValue] = [:]
        let error = axCopyAttributes(self, attributes: requested, options: []) { slots in
            for (attribute, slot) in zip(requested, slots) {
                if let decoded = AttributeValue(slot, interning: intern), values[attribute] == nil {
                    values[attribute] = decoded
                }
            }
        }
        return (error, values)
    }

    func actions() -> (answer: AXError, actions: [NSAccessibility.Action]) {
        var actions: [NSAccessibility.Action] = []
        let error = axCopyActionNames(self) { names in actions = names.map(NSAccessibility.Action.init(rawValue:)) }
        return (error, actions)
    }

    var role: NSAccessibility.Role? { (rawAttribute(.role).value as? String).map(NSAccessibility.Role.init(rawValue:)) }

    var frame: CGRect? {
        let read = axReadFrame(of: self)
        return read.hasFrame != 0 ? read.frame : nil
    }

    var parent: AXUIElement? { rawAttribute(.parent).value.flatMap(castAXUIElement) }

    var ancestors: UnfoldFirstSequence<AXUIElement> { sequence(first: self) { current in current.parent } }

    func element(_ id: Int, interning intern: (AXUIElement) -> Int) -> (answer: AXError, element: Element) {
        var values: [NSAccessibility.Attribute: AttributeValue] = [:]
        var actions: [NSAccessibility.Action] = []
        var descriptions: [NSAccessibility.Action: String] = [:]
        let meta = axReadElement(
            self,
            onAttribute: { attribute, slot in
                if let decoded = AttributeValue(slot, interning: intern), values[attribute] == nil {
                    values[attribute] = decoded
                }
            },
            onAction: { action, description in
                actions.append(action)
                if let description, descriptions[action] == nil { descriptions[action] = description }
            },
            needsDescription: { action in action.description == nil },
        )
        var read = Element(id: id, values: values, actions: actions, window: meta.flags.contains(.hasWindow) ? resolveWindow(drawing: meta.window) : nil)
        read.descriptions = descriptions
        if meta.settable >= 0 { read.settable = meta.settable != 0 }
        if meta.flags.contains(.hasRowCount) { read.rows = Int(meta.rowCount) }
        return (meta.error, read)
    }

    func element() throws(ApplicationFailure) -> (element: Element, handles: [AXUIElement]) {
        var handles: [AXUIElement] = [self]
        let (answer, read) = element(0) { handle in
            handles.append(handle)
            return handles.count - 1
        }
        guard answer == .success else { throw failure(answer, reading: "attributes") }
        return (read, handles)
    }

    func value(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> AttributeValue? {
        let result = rawAttribute(attribute)
        return switch result.error {
            case .success, .noValue, .attributeUnsupported: result.value.flatMap { value in AttributeValue(value) { _ in 0 } }
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func elements(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> [AXUIElement] {
        let result = rawAttribute(attribute)
        return switch result.error {
            case .success, .noValue, .attributeUnsupported: ((result.value as? [Any]) ?? result.value.map { slot in [slot] } ?? []).compactMap(castAXUIElement)
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: Any) throws(ApplicationFailure) -> Any? {
        var found: Any?
        let error = axCopyParameterizedAttribute(self, attribute: attribute, parameter: parameter) { value in found = value }
        return switch error {
            case .success, .noValue: found
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func runs(of read: Element, interning intern: (AXUIElement) -> Int) throws(ApplicationFailure) -> [Control.Run] {
        guard case .range(let start, let length) = read.values[.visibleCharacterRange] else { return [] }
        guard let span = axValue(range: CFRange(location: start, length: length)), let styled = try parameterized(.attributedStringForRange, span) as? NSAttributedString else { return [] }
        var collected: [(range: NSRange, attributes: [NSAttributedString.Key: Any])] = []
        enumerateAttributedRuns(of: styled) { range, attributes in collected.append((range, attributes)) }
        return try collected.map { run throws(ApplicationFailure) in
            let bounds = CFRange(location: start + run.range.location, length: run.range.length)
            let frame: Any? = try axValue(range: bounds).flatMap { boxed throws(ApplicationFailure) in try parameterized(.boundsForRange, boxed) }
            return Control.Run(
                range: Control.TextRange(location: bounds.location, length: bounds.length),
                text: styled.attributedSubstring(from: run.range).string,
                attributes: Dictionary(uniqueKeysWithValues: run.attributes.compactMap { key, value in AttributeValue(value, interning: intern).map { value in (key.rawValue, value) } }),
                frame: frame.flatMap { value in AttributeValue(value, interning: intern)?.rect },
            )
        }
    }

    func settable(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> Bool {
        let result = axIsAttributeSettable(self, attribute: attribute)
        return switch result.error {
            case .success: result.value != 0
            case .noValue, .attributeUnsupported: false
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    var name: String {
        let values = attributes(nameAttributes).values
        let role: String = values[.roleDescription]?.text.flatMap { text in text.isEmpty ? nil : text } ?? values[.role]?.text ?? NSAccessibility.Role.unknown.rawValue
        let label: String? = values[.title]?.text.flatMap { text in text.isEmpty ? nil : text } ?? values[.description]?.text.flatMap { text in text.isEmpty ? nil : text }
        return label.map { label in "\(role) \(String(reflecting: label))" } ?? role
    }

    func failure(_ error: AXError, reading attribute: String) -> ApplicationFailure {
        let application: String = process.flatMap { pid in processName(of: pid) } ?? "application"
        return ApplicationFailure(error, subject: "\(attribute) of \(application)", process: process) {
            ApplicationFailure(subject: "\(attribute) of \(self.name)", reason: .accessibility(error))
        }
    }
}
