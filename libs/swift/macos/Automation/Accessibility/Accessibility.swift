import AppKit
@unsafe @preconcurrency package import ApplicationServices
package import CasePaths
package import Encoding
package import Foundation
import Processes
import SPI.HIServices
import Synchronization
import System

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

// --- [SERVICES] ------------------------------------------------------------------------

final class AXNotificationObserver: Sendable {
    typealias Handler = @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void

    private final class State: Sendable {
        static let deliver: AXObserverCallbackWithInfo = { _, element, notification, info, refcon in
            guard let refcon = unsafe refcon else { return }
            let state: State = unsafe Unmanaged<State>.fromOpaque(refcon).takeUnretainedValue()
            let handler: Handler? = state.handler.withLock { held in held }
            handler?(element, NSAccessibility.Notification(rawValue: notification as String), (info as? [NSAccessibility.NotificationUserInfoKey: Any]) ?? [:])
        }

        let observer: AXObserver
        let handler: Mutex<Handler?>

        init(process: pid_t, handler: @escaping Handler) throws(ApplicationFailure) {
            var created: AXObserver?
            let answer: AXError = unsafe AXObserverCreateWithInfoCallback(process, Self.deliver, &created)
            guard answer == .success, let created else {
                throw ApplicationFailure(answer, subject: "AX notifications of \(ProcessInstance.name(of: process) ?? String(process))", process: process)
            }
            observer = created
            self.handler = Mutex(handler)
        }
    }

    private let state: State

    init(process: pid_t, handler: @escaping Handler) throws(ApplicationFailure) {
        state = try State(process: process, handler: handler)
        DispatchQueue.main.async { [state] in CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(state.observer), .commonModes) }
    }

    deinit {
        state.handler.withLock { held in held = nil }
        DispatchQueue.main.async { [state] in CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(state.observer), .commonModes) }
    }

    func addNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        unsafe AXObserverAddNotification(state.observer, element, notification.rawValue as CFString, Unmanaged.passUnretained(state).toOpaque())
    }

    func removeNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        AXObserverRemoveNotification(state.observer, element, notification.rawValue as CFString)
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

extension AXUIElement {
    // --- [IDENTITY]

    var process: pid_t? {
        var pid: pid_t = 0
        return unsafe AXUIElementGetPid(self, &pid) == .success ? pid : nil
    }

    var actualProcess: pid_t? {
        var pid: pid_t = 0
        return unsafe _AXUIElementGetActualPid(self, &pid) == .success ? pid : nil
    }

    var isRemoteWebContent: Bool {
        get throws(ApplicationFailure) { try actualProcess == process ? false : parameterizedAttributes().contains(.textMarkerRangeForUIElement) }
    }

    var drawingWindow: CGWindowID? {
        get throws(ApplicationFailure) {
            var window: CGWindowID = kCGNullWindowID
            let answer: AXError = unsafe _AXUIElementGetWindow(self, &window)
            return try answered(answer, window, reading: NSAccessibility.Attribute.window.rawValue)
        }
    }

    var window: CGWindowID? {
        get throws(ApplicationFailure) { try drawingWindow.map(resolveWindow(drawing:)) }
    }

    private func resolveWindow(drawing number: CGWindowID) throws(ApplicationFailure) -> CGWindowID {
        guard let process, let answering = actualProcess else { return number }
        let served: pid_t? = answering == process ? try responsibleProcess(of: process) : process
        guard let served, served != answering else { return number }
        let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionAll, of: served, remote: true)
        return rows.first { row in row.remote == number }?.number ?? number
    }

    // --- [READS]

    func rawAttribute(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, value: CFTypeRef?) {
        var value: CFTypeRef?
        let answer: AXError = unsafe AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value)
        return (answer, value)
    }

    func attributes(
        _ requested: [NSAccessibility.Attribute],
        interning intern: (AXUIElement) -> Int? = { _ in nil },
    ) -> (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue]) {
        var slots: CFArray?
        let error = unsafe AXUIElementCopyMultipleAttributeValues(self, requested.map(\.rawValue) as CFArray, [], &slots)
        let entries: [(NSAccessibility.Attribute, AttributeValue)] = zip(requested, (slots as? [AnyObject]) ?? []).compactMap {
            (attribute: NSAccessibility.Attribute, slot: AnyObject) -> (NSAccessibility.Attribute, AttributeValue)? in
            let value: AttributeValue? = AttributeValue(slot, interning: intern)
            return value.map { (value: AttributeValue) -> (NSAccessibility.Attribute, AttributeValue) in (attribute, value) }
        }
        return (error, Dictionary(entries) { first, _ in first })
    }

    func actions() -> (answer: AXError, actions: [NSAccessibility.Action]) {
        var names: CFArray?
        let error = unsafe AXUIElementCopyActionNames(self, &names)
        return (error, ((names as? [String]) ?? []).map(NSAccessibility.Action.init(rawValue:)))
    }

    var role: NSAccessibility.Role? {
        get throws(ApplicationFailure) {
            let read: (answer: AXError, value: CFTypeRef?) = rawAttribute(.role)
            return try answered(read.answer, read.value as? String, reading: NSAccessibility.Attribute.role.rawValue).map(NSAccessibility.Role.init(rawValue:))
        }
    }

    var frame: CGRect? {
        get throws(ApplicationFailure) {
            let read: (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue]) = attributes([.position, .size])
            return try answered(read.answer, read.values.frame, reading: "frame")
        }
    }

    var parent: AXUIElement? {
        get throws(ApplicationFailure) {
            let read: (answer: AXError, value: CFTypeRef?) = rawAttribute(.parent)
            return try answered(read.answer, read.value.flatMap(Self.decode), reading: NSAccessibility.Attribute.parent.rawValue)
        }
    }

    var ancestors: UnfoldFirstSequence<Result<AXUIElement, ApplicationFailure>> {
        sequence(first: .success(self)) { (link: Result<AXUIElement, ApplicationFailure>) -> Result<AXUIElement, ApplicationFailure>? in
            guard case .success(let current) = link else { return nil }
            return switch Result(catching: { () throws(ApplicationFailure) -> AXUIElement? in try current.parent }) {
                case .success(let parent?): .success(parent)
                case .success(.none): nil
                case .failure(let failure): .failure(failure)
            }
        }
    }

    func element(_ id: Int, interning intern: (AXUIElement) -> Int) throws(ApplicationFailure) -> (answer: AXError, element: Element) {
        var listing: CFArray?
        let listed: AXError = unsafe AXUIElementCopyAttributeNames(self, &listing)
        let names: [NSAccessibility.Attribute] = ((listing as? [String]) ?? []).map(NSAccessibility.Attribute.init(rawValue:))
        let read: (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue]) =
            listed == .success ? attributes(names.filter { name in name != .rows }, interning: intern) : (listed, [:])
        let offered: (answer: AXError, actions: [NSAccessibility.Action])? = read.answer == .success ? actions() : nil
        let performable: (answer: AXError, actions: [NSAccessibility.Action]) =
            switch offered {
                case .some((.success, let actions)): (.success, actions)
                case .some((.failure, _)), .some((.attributeUnsupported, _)), .some((.actionUnsupported, _)), .some((.notImplemented, _)): (.success, [])
                case .some((let unanswered, _)): (unanswered, [])
                case .none: (read.answer, [])
            }
        let described: (answer: AXError, descriptions: [NSAccessibility.Action: String]) = performable.actions.reduce(into: (answer: performable.answer, descriptions: [:])) { described, action in
            guard described.answer == .success, action.description == nil else { return }
            var text: CFString?
            let answer: AXError = unsafe AXUIElementCopyActionDescription(self, action.rawValue as CFString, &text)
            if answer == .success, let text, described.descriptions[action] == nil { described.descriptions[action] = text as String }
            if answer == .cannotComplete { described.answer = answer }
        }
        let role: NSAccessibility.Role? = described.answer == .success ? read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:)) : nil
        var writable: DarwinBoolean = false
        let settableRead: AXError? =
            switch (role, read.values[.editableAncestor]) {
                case (.some(.textField), _), (.some(.textArea), _), (.some, .some(.element)):
                    unsafe AXUIElementIsAttributeSettable(self, NSAccessibility.Attribute.value.rawValue as CFString, &writable)
                case (.some, _), (.none, _): nil
            }
        var count: CFIndex = 0
        let rowsRead: AXError? =
            unsafe described.answer == .success && names.contains(.rows) ? AXUIElementGetAttributeValueCount(self, NSAccessibility.Attribute.rows.rawValue as CFString, &count) : nil
        var drawing: CGWindowID = kCGNullWindowID
        let windowRead: AXError? =
            switch role {
                case .some(.window), .some(.sheet), .some(.drawer), .some(.popover): unsafe _AXUIElementGetWindow(self, &drawing)
                case .some, .none: nil
            }
        let element = Element(
            id: id,
            values: read.values,
            actions: performable.actions,
            window: try windowRead == .success ? resolveWindow(drawing: drawing) : nil,
            descriptions: described.descriptions,
            settable: settableRead == .success ? writable.boolValue : nil,
            rows: rowsRead == .success ? count : nil,
        )
        return ([settableRead, rowsRead, windowRead].contains(.cannotComplete) ? .cannotComplete : described.answer, element)
    }

    func element() throws(ApplicationFailure) -> (element: Element, handles: [AXUIElement]) {
        var handles: [AXUIElement] = [self]
        let (answer, read) = try element(0) { handle in
            handles.append(handle)
            return handles.count - 1
        }
        guard answer == .success else { throw failure(answer, reading: "attributes") }
        return (read, handles)
    }

    func value(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> AttributeValue? {
        let result = rawAttribute(attribute)
        return switch result.answer {
            case .success, .noValue, .attributeUnsupported: result.value.flatMap { value in AttributeValue(value) { _ in nil } }
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func elements(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> [AXUIElement] {
        let result = rawAttribute(attribute)
        return switch result.answer {
            case .success, .noValue, .attributeUnsupported: ((result.value as? [AnyObject]) ?? result.value.map { slot in [slot] } ?? []).compactMap(Self.decode)
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) throws(ApplicationFailure) -> CFTypeRef? {
        var value: CFTypeRef?
        let error = unsafe AXUIElementCopyParameterizedAttributeValue(self, attribute.rawValue as CFString, parameter, &value)
        return switch error {
            case .success, .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported: value
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func parameterizedAttributes() throws(ApplicationFailure) -> Set<NSAccessibility.ParameterizedAttribute> {
        var names: CFArray?
        let error: AXError = unsafe AXUIElementCopyParameterizedAttributeNames(self, &names)
        guard [.success, .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .notImplemented].contains(error) else {
            throw failure(error, reading: "parameterized attributes")
        }
        return Set(((names as? [String]) ?? []).map(NSAccessibility.ParameterizedAttribute.init(rawValue:)))
    }

    func elements(matching keys: [NSAccessibilitySearchKey], containing text: String?, visibleOnly: Bool) throws(ApplicationFailure) -> [AXUIElement] {
        let stated: [String: Any] = [NSAccessibilitySearchIdentifiersKey: keys.map(\.rawValue), NSAccessibilitySearchResultsLimitKey: UInt32.max, kAXVisibleOnlyKey: visibleOnly]
        let predicate: [String: Any] = stated.merging(text.map { text in [NSAccessibilitySearchTextKey: text] } ?? [:]) { first, _ in first }
        let found: CFTypeRef? = try parameterized(.uiElementsForSearchPredicateParameterizedAttribute, predicate as CFDictionary)
        return ((found as? [AnyObject]) ?? []).compactMap(Self.decode)
    }

    func runs(of read: Element, interning intern: (AXUIElement) -> Int) throws(ApplicationFailure) -> [Control.Run] {
        let listed: Set<NSAccessibility.ParameterizedAttribute> = try parameterizedAttributes()
        let visible: CFRange? = read.values[.visibleCharacterRange]?.range.flatMap { (range: (location: Int, length: Int)) -> CFRange? in
            range.length > 0 ? CFRange(location: range.location, length: range.length) : nil
        }
        let source: (start: Int, styled: CFTypeRef?, indexed: Bool) =
            switch (listed.contains(.attributedStringForRange) ? visible : nil, listed.isSuperset(of: [.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange])) {
                case (.some(let visible), _):
                    (
                        visible.location,
                        try AXValue.encode(visible).flatMap { (span: AXValue) throws(ApplicationFailure) -> CFTypeRef? in try parameterized(.attributedStringForRange, span) },
                        true,
                    )
                case (.none, true):
                    (
                        0,
                        try parameterized(.textMarkerRangeForUIElement, self).flatMap { (whole: CFTypeRef) throws(ApplicationFailure) -> CFTypeRef? in
                            try parameterized(.attributedStringForTextMarkerRange, whole)
                        },
                        false,
                    )
                case (.none, false): (0, nil, true)
            }
        guard let styled = source.styled as? NSAttributedString else { return [] }
        let start: Int = source.start
        let ends: [Int] = source.indexed && listed.isSuperset(of: [.lineForIndex, .rangeForLine]) ? [start, start + max(styled.length - 1, 0)] : []
        let lines: [Int] = try ends.map { (index: Int) throws(ApplicationFailure) -> Int? in
            (try parameterized(.lineForIndex, index as NSNumber) as? NSNumber).map(\.intValue).flatMap { (line: Int) -> Int? in line == NSNotFound ? nil : line }
        }.compactMap(\.self)
        let following: [Int] = lines.count == 2 ? Array(stride(from: lines[0] + 1, through: lines[1], by: 1)) : []
        let breaks: [Int] = try following.map { (line: Int) throws(ApplicationFailure) -> Int? in
            try parameterized(.rangeForLine, line as NSNumber).flatMap { (value: CFTypeRef) -> Int? in
                AttributeValue(value, interning: intern)?.range.map { (range: (location: Int, length: Int)) -> Int in range.location - start }
            }
        }.compactMap(\.self)
        var collected: [(range: NSRange, attributes: [NSAttributedString.Key: Any])] = []
        unsafe styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, range, _ in
            let cuts: [Int] = [range.location] + breaks.filter { (cut: Int) -> Bool in range.location < cut && cut < NSMaxRange(range) } + [NSMaxRange(range)]
            collected += zip(cuts, cuts.dropFirst()).map { (pair: (Int, Int)) -> (range: NSRange, attributes: [NSAttributedString.Key: Any]) in
                (NSRange(location: pair.0, length: pair.1 - pair.0), attributes)
            }
        }
        return try collected.map { run throws(ApplicationFailure) in
            let bounds = CFRange(location: start + run.range.location, length: run.range.length)
            let frame: CFTypeRef? =
                try source.indexed && listed.contains(.boundsForRange)
                ? AXValue.encode(bounds).flatMap { (boxed: AXValue) throws(ApplicationFailure) -> CFTypeRef? in try parameterized(.boundsForRange, boxed) } : nil
            return Control.Run(
                range: Control.TextRange(location: bounds.location, length: bounds.length),
                text: styled.attributedSubstring(from: run.range).string,
                attributes: Dictionary(
                    uniqueKeysWithValues: run.attributes.compactMap { key, value in AttributeValue(value as CFTypeRef, interning: intern).map { value in (key.rawValue, value) } }
                ),
                frame: frame.flatMap { value in AttributeValue(value, interning: intern)?.rect }.flatMap { (rect: CGRect) -> CGRect? in rect.isEmpty ? nil : rect },
            )
        }
    }

    func settable(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> Bool {
        var settable: DarwinBoolean = false
        let error = unsafe AXUIElementIsAttributeSettable(self, attribute.rawValue as CFString, &settable)
        return switch error {
            case .success: settable.boolValue
            case .noValue, .attributeUnsupported: false
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    var name: String {
        let values = attributes([.roleDescription, .role, .title, .description]).values
        let role: String = values[.roleDescription]?.text.flatMap { text in text.isEmpty ? nil : text } ?? values[.role]?.text ?? NSAccessibility.Role.unknown.rawValue
        let label: String? = values[.title]?.text.flatMap { text in text.isEmpty ? nil : text } ?? values[.description]?.text.flatMap { text in text.isEmpty ? nil : text }
        return label.map { label in "\(role) \(String(reflecting: label))" } ?? role
    }

    func failure(_ error: AXError, reading attribute: String) -> ApplicationFailure {
        let subject: String = process.flatMap(ProcessInstance.name(of:)).map { application in "\(attribute) of \(application)" } ?? attribute
        return ApplicationFailure(error, subject: subject, process: process) {
            ApplicationFailure(subject: "\(attribute) of \(self.name)", reason: .accessibility(error))
        }
    }

    func answered<Value>(_ answer: AXError, _ value: Value?, reading attribute: String) throws(ApplicationFailure) -> Value? {
        switch answer {
            case .success: value
            case .cannotComplete, .apiDisabled: throw failure(answer, reading: attribute)
            default: nil
        }
    }
}
