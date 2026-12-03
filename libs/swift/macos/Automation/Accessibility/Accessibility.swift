import AppKit
@unsafe @preconcurrency package import ApplicationServices
import CAutomation
package import CasePaths
package import Encoding
package import Foundation
import SPI

// --- [CONSTANTS] -----------------------------------------------------------------------

let messagingTimeout: Duration = .seconds(1)
let numberFormat: FloatingPointFormatStyle<Double> = FloatingPointFormatStyle(locale: Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.significantDigits(1...17))
private let windowRoles: Set<NSAccessibility.Role> = [.window, .sheet, .drawer, .popover]
private let nameAttributes: [NSAccessibility.Attribute] = [.roleDescription, .role, .title, .description]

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
    var recognized: RecognizedLine?

    func text(_ attribute: NSAccessibility.Attribute) -> String? { values[attribute]?.text.flatMap { text in text.isEmpty ? nil : text } }

    var role: NSAccessibility.Role? { text(.role).map(NSAccessibility.Role.init(rawValue:)) }

    var subrole: NSAccessibility.Subrole? { text(.subrole).map(NSAccessibility.Subrole.init(rawValue:)) }

    var frame: CGRect? { values[.position]?.point.flatMap { origin in values[.size]?.size.map { size in CGRect(origin: origin, size: size) } } }

    var activation: CGPoint? { values[.activationPoint]?.point }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
                case CFURLGetTypeID(): (object as? URL).map { url in .url(value: filePathURL(for: url)) }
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
        let decoded: Self?
        switch AXValueGetType(boxed) {
            case .cgPoint:
                let result = axPoint(from: boxed)
                decoded = result.ok ? .point(value: result.value) : nil
            case .cgSize:
                let result = axSize(from: boxed)
                decoded = result.ok ? .size(value: result.value) : nil
            case .cgRect:
                let result = axRect(from: boxed)
                decoded = result.ok ? .rect(value: result.value) : nil
            case .cfRange:
                let result = axRange(from: boxed)
                decoded = result.ok ? .range(location: result.value.location, length: result.value.length) : nil
            case .axError:
                let result = axError(from: boxed)
                decoded = result.ok && ![.noValue, .attributeUnsupported].contains(result.value) ? .refused(error: Lenient(rawValue: result.value.rawValue)) : nil
            case .illegal: decoded = nil
            @unknown default: decoded = nil
        }
        guard let decoded else { return nil }
        self = decoded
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
        let result = actualPID(of: self)
        return result.error == .success ? result.pid : nil
    }

    var drawingWindow: CGWindowID? {
        let result = windowNumber(of: self)
        return result.error == .success ? result.window : nil
    }

    var window: CGWindowID? {
        guard let number = drawingWindow else { return nil }
        guard let process, let answering = actualProcess else { return number }
        let served: pid_t = answering == process ? responsiblePID(process) : process
        guard served != answering else { return number }
        return InstanceState.Window.all(.optionAll, of: served, options: [.remote]).first { row in row.remote == number }?.number ?? number
    }

    // --- [READS]

    private func copy(interning intern: (AXUIElement) -> Int) -> (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue]) {
        var names: [String] = []
        let listed: AXError = axCopyAttributeNames(self) { names = $0 }
        guard listed == .success else { return (listed, [:]) }
        let attributes: [NSAccessibility.Attribute] = names.map(NSAccessibility.Attribute.init(rawValue:)).filter { attribute in attribute != .rows }
        var values: [Any] = []
        let answer: AXError = axCopyMultipleAttributeValues(self, attributes: attributes.map(\.rawValue), options: []) { values = $0 }
        let pairs = zip(attributes, values).compactMap { attribute, slot in AttributeValue(slot, interning: intern).map { value in (attribute, value) } }
        return (answer, Dictionary(pairs) { first, _ in first })
    }

    func attributes(_ requested: [NSAccessibility.Attribute], interning intern: (AXUIElement) -> Int = { _ in 0 }) -> (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue]) {
        var values: [Any] = []
        let answer: AXError = axCopyMultipleAttributeValues(self, attributes: requested.map(\.rawValue), options: []) { values = $0 }
        let pairs = zip(requested, values).compactMap { attribute, slot in AttributeValue(slot, interning: intern).map { value in (attribute, value) } }
        return (answer, Dictionary(pairs) { first, _ in first })
    }

    func attribute(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, value: Any?) {
        var copied: Any?
        let answer: AXError = axCopyAttributeValue(self, attribute: attribute) { copied = $0 }
        return (answer, copied)
    }

    func actions() -> (answer: AXError, actions: [NSAccessibility.Action]) {
        var names: [String] = []
        let answer: AXError = axCopyActionNames(self) { names = $0 }
        return (answer, names.map(NSAccessibility.Action.init(rawValue:)))
    }

    var role: NSAccessibility.Role? { (attribute(.role).value as? String).map(NSAccessibility.Role.init(rawValue:)) }

    var subrole: NSAccessibility.Subrole? { (attribute(.subrole).value as? String).map(NSAccessibility.Subrole.init(rawValue:)) }

    var frame: CGRect? {
        let values = attributes([.position, .size]).values
        return values[.position]?.point.flatMap { origin in values[.size]?.size.map { size in CGRect(origin: origin, size: size) } }
    }

    var parent: AXUIElement? { attribute(.parent).value.flatMap(castAXUIElement) }

    var children: [AXUIElement] { (attribute(.children).value as? [Any])?.compactMap(castAXUIElement) ?? [] }

    var ancestors: UnfoldFirstSequence<AXUIElement> { sequence(first: self) { current in current.parent } }

    func element(_ id: Int, interning intern: (AXUIElement) -> Int) -> (answer: AXError, element: Element) {
        let answered: [AXError] = [.success, .failure, .attributeUnsupported, .actionUnsupported]
        let (answer, values) = copy(interning: intern)
        let actionRead: (answer: AXError, actions: [NSAccessibility.Action]) = answer == .success ? actions() : (answer, [])
        var read = Element(id: id, values: values, actions: actionRead.actions, window: nil)
        let reading: Bool = answered.contains(actionRead.answer)
        let descriptions: [(answer: AXError, row: (NSAccessibility.Action, String)?)] = (reading ? read.actions : []).filter { action in action.description == nil }.map { action in
            var text: String?
            let answer: AXError = axCopyActionDescription(self, action: action) { text = $0 }
            return (answer, answer == .success ? text.map { text in (action, text) } : nil)
        }
        let settableResult: AXBoolResult? = reading && Control.Kind(read, measured: false) == .text ? axIsAttributeSettable(self, attribute: .value) : nil
        let countResult: AXCountResult? = reading && Control.Kind(read, measured: false) == .collection ? axAttributeValueCount(self, attribute: .rows) : nil
        let unanswered: AXError? = (descriptions.map(\.answer) + [settableResult?.error, countResult?.error].compactMap(\.self)).first { error in error == .cannotComplete }
        read.window = answer == .success && read.role.map(windowRoles.contains) == true ? window : nil
        read.descriptions = Dictionary(descriptions.compactMap(\.row)) { first, _ in first }
        read.settable = settableResult.flatMap { result in result.error == .success ? result.value : nil }
        read.rows = countResult.flatMap { result in result.error == .success ? result.count : nil }
        return ((reading ? nil : actionRead.answer) ?? unanswered ?? answer, read)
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
        let (answer, value) = self.attribute(attribute)
        return switch answer {
            case .success, .noValue, .attributeUnsupported: value.flatMap { value in AttributeValue(value) { _ in 0 } }
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func elements(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> [AXUIElement] {
        let (answer, value) = self.attribute(attribute)
        return switch answer {
            case .success, .noValue, .attributeUnsupported: ((value as? [Any]) ?? value.map { slot in [slot] } ?? []).compactMap(castAXUIElement)
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: Any) throws(ApplicationFailure) -> Any? {
        var copied: Any?
        let answer = axCopyParameterizedAttributeValue(self, attribute: attribute, parameter: parameter) { copied = $0 }
        return switch answer {
            case .success, .noValue: copied
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func runs(of read: Element, interning intern: (AXUIElement) -> Int) throws(ApplicationFailure) -> [Control.Run] {
        guard case .range(let start, let length) = read.values[.visibleCharacterRange] else { return [] }
        guard let span = axValue(range: CFRange(location: start, length: length)), let styled = try parameterized(.attributedStringForRange, span) as? NSAttributedString else { return [] }
        var spans: [(range: NSRange, attributes: [NSAttributedString.Key: Any])] = []
        enumerateAttributedString(styled) { attributes, range in spans.append((range, attributes)) }
        return try spans.map { range, attributes throws(ApplicationFailure) in
            let bounds = CFRange(location: start + range.location, length: range.length)
            let frame: Any? = try axValue(range: bounds).flatMap { boxed throws(ApplicationFailure) in try parameterized(.boundsForRange, boxed) }
            return Control.Run(
                range: Control.TextRange(location: bounds.location, length: bounds.length),
                text: styled.attributedSubstring(from: range).string,
                attributes: Dictionary(uniqueKeysWithValues: attributes.compactMap { key, value in AttributeValue(value, interning: intern).map { value in (key.rawValue, value) } }),
                frame: frame.flatMap { value in AttributeValue(value, interning: intern)?.rect },
            )
        }
    }

    func settable(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> Bool {
        let result = axIsAttributeSettable(self, attribute: attribute)
        return switch result.error {
            case .success: result.value
            case .noValue, .attributeUnsupported: false
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func write(_ attribute: NSAccessibility.Attribute, _ value: Any, subject: String? = nil) throws(ApplicationFailure) {
        let written: AXError = axSetAttributeValue(self, attribute: attribute, value: value)
        guard written == .success else { throw ApplicationFailure(written, subject: subject ?? "\(attribute.rawValue) of \(name)", process: process, call: .action) }
    }

    var name: String {
        let values = attributes(nameAttributes).values
        let role: String = values[.roleDescription]?.text.flatMap { text in text.isEmpty ? nil : text } ?? values[.role]?.text ?? NSAccessibility.Role.unknown.rawValue
        let label: String? = values[.title]?.text.flatMap { text in text.isEmpty ? nil : text } ?? values[.description]?.text.flatMap { text in text.isEmpty ? nil : text }
        return label.map { label in "\(role) \(String(reflecting: label))" } ?? role
    }

    func failure(_ error: AXError, reading attribute: String) -> ApplicationFailure {
        let application: String = process.flatMap(NSRunningApplication.init(processIdentifier:))?.name ?? "application"
        return ApplicationFailure(error, subject: "\(attribute) of \(application)", process: process) {
            ApplicationFailure(subject: "\(attribute) of \(self.name)", reason: .accessibility(error))
        }
    }
}
