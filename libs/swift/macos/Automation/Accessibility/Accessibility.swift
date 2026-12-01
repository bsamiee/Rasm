import AppKit
@unsafe @preconcurrency package import ApplicationServices
package import CasePaths
import CasePathsCore
package import Encoding
package import Foundation
import SPI

// --- [CONSTANTS] -----------------------------------------------------------------------

let messagingTimeout: Duration = .seconds(1)
let numberFormat: FloatingPointFormatStyle<Double> = FloatingPointFormatStyle(locale: Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.significantDigits(1...17))
private let windowRoles: Set<NSAccessibility.Role> = [.window, .sheet, .drawer, .popover]

extension NSAccessibility.Attribute {
    static let manualAccessibility = Self(rawValue: kAXManualAccessibilityAttribute)
    static let valueIncrement = Self(rawValue: kAXValueIncrementAttribute)
    static let selectedTextMarkerRange = Self(rawValue: kAXSelectedTextMarkerRangeAttribute)
}

extension NSAccessibility.ParameterizedAttribute {
    static let selectTextWithCriteria = Self(rawValue: kAXSelectTextWithCriteriaParameterizedAttribute)
    static let textMarkerRangeForUIElement = Self(rawValue: kAXTextMarkerRangeForUIElementParameterizedAttribute)
    static let indexForTextMarker = Self(rawValue: kAXIndexForTextMarkerParameterizedAttribute)
}

extension NSAccessibility.Notification {
    static let menuOpened = Self(rawValue: kAXMenuOpenedNotification)
    static let menuClosed = Self(rawValue: kAXMenuClosedNotification)
    static let layoutComplete = Self(rawValue: kAXLayoutCompleteNotification)
    static let loadComplete = Self(rawValue: kAXLoadCompleteNotification)
}

// --- [MODELS] --------------------------------------------------------------------------

@CasePathable
@dynamicMemberLookup
package enum Fact: CaseTagged, Hashable, Sendable {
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
    var facts: [NSAccessibility.Attribute: Fact]
    let actions: [NSAccessibility.Action]
    var window: CGWindowID?
    var descriptions: [NSAccessibility.Action: String] = [:]
    var settable: Bool?
    var rows: Int?
    var recognized: RecognizedLine?

    func text(_ attribute: NSAccessibility.Attribute) -> String? { facts[attribute]?.text.flatMap { text in text.isEmpty ? nil : text } }

    var role: NSAccessibility.Role? { text(.role).map(NSAccessibility.Role.init(rawValue:)) }

    var subrole: NSAccessibility.Subrole? { text(.subrole).map(NSAccessibility.Subrole.init(rawValue:)) }

    var frame: CGRect? { facts[.position]?.point.flatMap { origin in facts[.size]?.size.map { size in CGRect(origin: origin, size: size) } } }

    var activation: CGPoint? { facts[.activationPoint]?.point }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Fact {
    init?(_ value: CFTypeRef, interning intern: (AXUIElement) -> Int) {
        let fact: Self? =
            switch CFGetTypeID(value) {
                case CFBooleanGetTypeID(): (value as? Bool).map(Self.bool(value:))
                case CFNumberGetTypeID():
                    (value as? NSNumber).map { (number: NSNumber) -> Self in CFNumberIsFloatType(number as CFNumber) ? .real(value: number.doubleValue) : .integer(value: number.intValue) }
                case CFStringGetTypeID(): (value as? String).map(Self.text(value:))
                case CFAttributedStringGetTypeID(): (value as? NSAttributedString).map { (text: NSAttributedString) -> Self in .text(value: text.string) }
                case CFDateGetTypeID(): (value as? Date).map(Self.date(value:))
                case CFURLGetTypeID(): (value as? URL).map { (url: URL) -> Self in .url(value: unsafe CFURLCreateFilePathURL(nil, url as CFURL, nil)?.takeRetainedValue() as URL? ?? url) }
                case CFArrayGetTypeID(): (value as? [AnyObject]).map { (items: [AnyObject]) -> Self in .list(values: items.compactMap { item in Self(item, interning: intern) }) }
                case CFDictionaryGetTypeID():
                    (value as? [String: AnyObject]).map { (fields: [String: AnyObject]) -> Self in .record(fields: fields.compactMapValues { field in Self(field, interning: intern) }) }
                case CGColor.typeID:
                    CGColorSpace(name: CGColorSpace.sRGB).flatMap { space in unsafe unsafeDowncast(value, to: CGColor.self).converted(to: space, intent: .defaultIntent, options: nil)?.components }
                        .flatMap { (parts: [CGFloat]) -> Self? in parts.count == 4 ? .color(red: parts[0], green: parts[1], blue: parts[2], alpha: parts[3]) : nil }
                case AXUIElementGetTypeID(): .element(id: intern(unsafe unsafeDowncast(value, to: AXUIElement.self)))
                case AXValueGetTypeID(): Self(unsafe unsafeDowncast(value, to: AXValue.self))
                default: nil
            }
        guard let fact else { return nil }
        self = fact
    }

    init?(_ boxed: AXValue) {
        let fact: Self? =
            switch AXValueGetType(boxed) {
                case .cgPoint: boxed.unpack(into: CGPoint.zero).map(Self.point(value:))
                case .cgSize: boxed.unpack(into: CGSize.zero).map(Self.size(value:))
                case .cgRect: boxed.unpack(into: CGRect.zero).map(Self.rect(value:))
                case .cfRange: boxed.unpack(into: CFRange()).map { (range: CFRange) -> Self in .range(location: range.location, length: range.length) }
                case .axError:
                    boxed.unpack(into: AXError.success).flatMap { (error: AXError) -> Self? in
                        [.noValue, .attributeUnsupported].contains(error) ? nil : .refused(error: Lenient(rawValue: error.rawValue))
                    }
                case .illegal: nil
                @unknown default: nil
            }
        guard let fact else { return nil }
        self = fact
    }
}

extension Fact.Scalar: CustomStringConvertible {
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

    var accessibility: CFTypeRef? {
        switch self {
            case .bool(let flag): flag as NSNumber
            case .number(let number): number as NSNumber
            case .text(let text): text as CFString
            case .date(let date): date as CFDate
            case .rect(var frame): unsafe AXValueCreate(.cgRect, &frame)
        }
    }
}

extension AXValue {
    fileprivate func unpack<Value: BitwiseCopyable>(into empty: Value) -> Value? {
        var value = empty
        return unsafe AXValueGetValue(self, AXValueGetType(self), &value) ? value : nil
    }
}

extension AXUIElement {
    // --- [IDENTITY]

    var process: pid_t? {
        var pid: pid_t = 0
        return unsafe AXUIElementGetPid(self, &pid) == .success ? pid : nil
    }

    var actualProcess: pid_t? {
        var pid: pid_t = 0
        return unsafe SPI.actualProcess(self, &pid) == .success ? pid : nil
    }

    var drawingWindow: CGWindowID? {
        var number: CGWindowID = 0
        return unsafe windowNumber(self, &number) == .success ? number : nil
    }

    var window: CGWindowID? {
        guard let number = drawingWindow else { return nil }
        guard let process, let answering = actualProcess else { return number }
        let served: pid_t = answering == process ? responsiblePID(process) : process
        guard served != answering else { return number }
        return InstanceState.Window.all(.optionAll, of: served).first { row in row.remote == number }?.number ?? number
    }

    // --- [READS]

    private func copy(interning intern: (AXUIElement) -> Int) -> (answer: AXError, facts: [NSAccessibility.Attribute: Fact]) {
        var names: CFArray?
        var values: CFArray?
        let listed: AXError = unsafe AXUIElementCopyAttributeNames(self, &names)
        let attributes: [NSAccessibility.Attribute] = (names as? [String] ?? []).map(NSAccessibility.Attribute.init(rawValue:)).filter { attribute in attribute != .rows }
        let answer: AXError = listed == .success ? unsafe AXUIElementCopyMultipleAttributeValues(self, attributes.map(\.rawValue) as CFArray, [], &values) : listed
        let facts = zip(attributes, values as? [AnyObject] ?? []).compactMap { attribute, slot in Fact(slot, interning: intern).map { fact in (attribute, fact) } }
        return (answer, Dictionary(facts) { first, _ in first })
    }

    func element(_ id: Int, interning intern: (AXUIElement) -> Int) -> (answer: AXError, element: Element) {
        let answered: [AXError] = [.success, .failure, .attributeUnsupported, .actionUnsupported]
        var names: CFArray?
        var writable: DarwinBoolean = false
        var total: CFIndex = 0
        let (answer, facts) = copy(interning: intern)
        let acted: AXError = answer == .success ? unsafe AXUIElementCopyActionNames(self, &names) : answer
        var read = Element(id: id, facts: facts, actions: (names as? [String] ?? []).map(NSAccessibility.Action.init(rawValue:)), window: nil)
        let reading: Bool = answered.contains(acted)
        let descriptions: [(answer: AXError, row: (NSAccessibility.Action, String)?)] = (reading ? read.actions : []).filter { action in action.description == nil }.map {
            (action: NSAccessibility.Action) -> (answer: AXError, row: (NSAccessibility.Action, String)?) in
            var text: CFString?
            let answer: AXError = unsafe AXUIElementCopyActionDescription(self, action.rawValue as CFString, &text)
            return (answer, answer == .success ? (text as String?).map { text in (action, text) } : nil)
        }
        let settable: AXError? =
            reading && Control.Kind(read, measured: false) == .text
            ? unsafe AXUIElementIsAttributeSettable(self, NSAccessibility.Attribute.value.rawValue as CFString, &writable) : nil
        let counted: AXError? =
            reading && Control.Kind(read, measured: false) == .multi
            ? unsafe AXUIElementGetAttributeValueCount(self, NSAccessibility.Attribute.rows.rawValue as CFString, &total) : nil
        let unanswered: AXError? = (descriptions.map(\.answer) + [settable, counted].compactMap(\.self)).first { (error: AXError) -> Bool in error == .cannotComplete }
        read.window = answer == .success && read.role.map(windowRoles.contains) == true ? window : nil
        read.descriptions = Dictionary(descriptions.compactMap(\.row)) { first, _ in first }
        read.settable = settable == .success ? writable.boolValue : nil
        read.rows = counted == .success ? total : nil
        return ((reading ? nil : acted) ?? unanswered ?? answer, read)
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

    func fact(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> Fact? {
        var value: CFTypeRef?
        return switch unsafe AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value) {
            case .success, .noValue, .attributeUnsupported: value.flatMap { (value: CFTypeRef) -> Fact? in Fact(value) { _ in 0 } }
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func elements(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> [AXUIElement] {
        var value: CFTypeRef?
        return switch unsafe AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value) {
            case .success, .noValue, .attributeUnsupported:
                ((value as? [AnyObject]) ?? value.map { slot in [slot] } ?? []).compactMap { (slot: CFTypeRef) -> AXUIElement? in
                    CFGetTypeID(slot) == AXUIElementGetTypeID() ? unsafe unsafeDowncast(slot, to: AXUIElement.self) : nil
                }
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) throws(ApplicationFailure) -> CFTypeRef? {
        var value: CFTypeRef?
        return switch unsafe AXUIElementCopyParameterizedAttributeValue(self, attribute.rawValue as CFString, parameter, &value) {
            case .success, .noValue: value
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func runs(of read: Element, interning intern: (AXUIElement) -> Int) throws(ApplicationFailure) -> [Control.Run] {
        guard case .range(let start, let length) = read.facts[.visibleCharacterRange] else { return [] }
        var visible = CFRange(location: start, length: length)
        let span: AXValue? = unsafe AXValueCreate(.cfRange, &visible)
        guard let span, let styled = try parameterized(.attributedStringForRange, span) as? NSAttributedString else { return [] }
        var spans: [(range: NSRange, attributes: [NSAttributedString.Key: Any])] = []
        unsafe styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, range, _ in spans.append((range, attributes)) }
        return try spans.map { (range: NSRange, attributes: [NSAttributedString.Key: Any]) throws(ApplicationFailure) -> Control.Run in
            var bounds = CFRange(location: start + range.location, length: range.length)
            let boxed: AXValue? = unsafe AXValueCreate(.cfRange, &bounds)
            let frame: CFTypeRef? = try boxed.flatMap { boxed throws(ApplicationFailure) in try parameterized(.boundsForRange, boxed) }
            return Control.Run(
                range: Control.TextRange(location: bounds.location, length: bounds.length),
                text: styled.attributedSubstring(from: range).string,
                attributes: Dictionary(uniqueKeysWithValues: attributes.compactMap { key, value in Fact(value as AnyObject, interning: intern).map { fact in (key.rawValue, fact) } }),
                frame: frame.flatMap { value in Fact(value, interning: intern)?.rect },
            )
        }
    }

    func settable(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> Bool {
        var settable: DarwinBoolean = false
        return switch unsafe AXUIElementIsAttributeSettable(self, attribute.rawValue as CFString, &settable) {
            case .success: settable.boolValue
            case .noValue, .attributeUnsupported: false
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    var name: String {
        let named = Element(id: 0, facts: copy { _ in 0 }.facts, actions: [], window: nil)
        let role: String = named.text(.roleDescription) ?? (named.role ?? .unknown).rawValue
        return (named.text(.title) ?? named.text(.description)).map { label in "\(role) \(String(reflecting: label))" } ?? role
    }

    func failure(_ error: AXError, reading attribute: String) -> ApplicationFailure {
        let application: String = process.flatMap(NSRunningApplication.init(processIdentifier:))?.name ?? "the application"
        return ApplicationFailure(error, subject: "\(attribute) of \(application)", process: process) {
            ApplicationFailure(subject: "\(attribute) of \(self.name)", reason: .accessibility(error))
        }
    }
}
