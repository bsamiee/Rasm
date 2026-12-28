public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import MemberwiseInit
internal import OrderedCollections

// --- [VALUES] --------------------------------------------------------------------------

extension AXMenuItemModifiers { public static let function = Self(rawValue: 1 << 4) }

extension NSAccessibility.Attribute {
    public static let ariaCurrent = Self(rawValue: kAXARIACurrentAttribute)
    public static let ariaPosInSet = Self(rawValue: kAXARIAPosInSetAttribute)
    public static let ariaRowCount = Self(rawValue: kAXARIARowCountAttribute)
    public static let ariaSetSize = Self(rawValue: kAXARIASetSizeAttribute)
    public static let attributedDescription = Self(rawValue: "AXAttributedDescription")
    public static let chromeAXNodeId = Self(rawValue: "ChromeAXNodeId")
    public static let contentSize = ax_content_size_attribute()
    public static let domIdentifier = Self(rawValue: kAXDOMIdentifierAttribute)
    public static let editableAncestor = Self(rawValue: kAXEditableAncestorAttribute)
    public static let enhancedUserInterface = ax_enhanced_user_interface_attribute()
    public static let fullScreen = ax_full_screen_attribute()
    public static let hasPopup = Self(rawValue: kAXHasPopupAttribute)
    public static let invalid = Self(rawValue: kAXInvalidAttribute)
    public static let loaded = Self(rawValue: kAXLoadedAttribute)
    public static let loadingProgress = Self(rawValue: kAXLoadingProgressAttribute)
    public static let manualAccessibility = Self(rawValue: "AXManualAccessibility")
    public static let menuItemCmdChar = Self(rawValue: kAXMenuItemCmdCharAttribute)
    public static let menuItemCmdGlyph = Self(rawValue: kAXMenuItemCmdGlyphAttribute)
    public static let menuItemCmdModifiers = Self(rawValue: kAXMenuItemCmdModifiersAttribute)
    public static let menuItemCmdVirtualKey = Self(rawValue: kAXMenuItemCmdVirtualKeyAttribute)
    public static let menuItemMarkChar = Self(rawValue: kAXMenuItemMarkCharAttribute)
    public static let menuItemPrimaryUIElement = Self(rawValue: kAXMenuItemPrimaryUIElementAttribute)
    public static let popupValue = Self(rawValue: kAXPopupValueAttribute)
    public static let preferredLanguage = ax_preferred_language_attribute()
    public static let sections = ax_sections_attribute()
    public static let selectedTextMarkerRange = Self(rawValue: kAXSelectedTextMarkerRangeAttribute)
    public static let supportsEventProcessedNotification = ax_supports_event_processed_attribute()
    public static let supportsMainThreadIdleNotification = ax_supports_main_thread_idle_attribute()
    public static let userInputLabels = ax_user_input_labels_attribute()
    public static let valueIncrement = Self(rawValue: kAXValueIncrementAttribute)
    public static let valueWraps = Self(rawValue: kAXValueWrapsAttribute)
}

extension NSAccessibility.ParameterizedAttribute {
    public static let attributedStringForTextMarkerRange = Self(rawValue: kAXAttributedStringForTextMarkerRangeParameterizedAttribute)
    public static let indexForTextMarker = Self(rawValue: kAXIndexForTextMarkerParameterizedAttribute)
    public static let scrollToShowDescendant = ax_scroll_to_show_descendant_attribute()
    public static let selectTextWithCriteria = Self(rawValue: "AXSelectTextWithCriteria")
    public static let stringForTextMarkerRange = Self(rawValue: kAXStringForTextMarkerRangeParameterizedAttribute)
    public static let textMarkerForIndex = Self(rawValue: kAXTextMarkerForIndexParameterizedAttribute)
    public static let textMarkerRangeForUIElement = Self(rawValue: kAXTextMarkerRangeForUIElementParameterizedAttribute)
}

extension NSAccessibility.Role {
    public static let dateField = Self(rawValue: kAXDateFieldRole)
    public static let timeField = Self(rawValue: kAXTimeFieldRole)
}

extension NSAccessibility.Subrole {
    public static let applicationAlertDialog = Self(rawValue: kAXApplicationAlertDialogSubrole)
    public static let applicationDialog = Self(rawValue: kAXApplicationDialogSubrole)
    public static let segment = ax_segment_subrole()
}

// --- [TYPES] ---------------------------------------------------------------------------

protocol AXValueContent { static var valueType: AXValueType { get } }

protocol CoreFoundationType: AnyObject { static var typeID: CFTypeID { get } }

extension CoreFoundationType {
    static func decode(_ value: CFTypeRef) -> Self? {
        switch CFGetTypeID(value) {
        case typeID: unsafe unsafeDowncast(value, to: Self.self)
        default: nil
        }
    }
}

@MemberwiseInit(.package) package struct AXElementHandle: Hashable, Sendable { @Init(label: "_") package let element: AXUIElement }

// --- [OPERATIONS] ----------------------------------------------------------------------

func written<Value, Status, Failure: Error>(_ initial: Value, by call: (inout Value) throws(Failure) -> Status) throws(Failure) -> (Status, Value) {
    var value = initial
    let status = try call(&value)
    return (status, value)
}

extension AXTextMarker: CoreFoundationType { static var typeID: CFTypeID { AXTextMarkerGetTypeID() } }
extension AXTextMarkerRange: CoreFoundationType { static var typeID: CFTypeID { AXTextMarkerRangeGetTypeID() } }
extension AXUIElement: CoreFoundationType { static var typeID: CFTypeID { AXUIElementGetTypeID() } }

extension AXError: AXValueContent { static var valueType: AXValueType { .axError } }
extension CFRange: AXValueContent { static var valueType: AXValueType { .cfRange } }
extension CGPoint: AXValueContent { static var valueType: AXValueType { .cgPoint } }
extension CGRect: AXValueContent { static var valueType: AXValueType { .cgRect } }
extension CGSize: AXValueContent { static var valueType: AXValueType { .cgSize } }

extension AXValue {
    static func encode<Content: AXValueContent & BitwiseCopyable>(_ content: Content) -> AXValue? { withUnsafePointer(to: content) { structure in unsafe AXValueCreate(Content.valueType, structure) } }

    func decode<Content: AXValueContent & BitwiseCopyable>(_ zero: Content, accepting valid: (Content) -> Bool = { _ in true }) -> Content? {
        let (decoded, content) = written(zero) { content in unsafe AXValueGetValue(self, Content.valueType, &content) }
        return switch decoded {
        case true where valid(content): content
        default: nil
        }
    }
}

extension AXError {
    package var isAbsent: Bool {
        switch self {
        case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .actionUnsupported, .notImplemented: true
        default: false
        }
    }

    package func answered<Value>(_ value: Value?, process: pid_t?, call: AccessibilityCall = .read) throws(AccessibilityError) -> Value? {
        switch (self, call, value) {
        case (.success, _, let value?): value
        case (.success, _, nil): throw .missing
        case (let absent, .read, _) where absent.isAbsent: nil
        case (let refused, _, _): throw AccessibilityError(refused, process: process, call: call)
        }
    }

    package func check(process: pid_t?, call: AccessibilityCall = .read) throws(AccessibilityError) {
        switch self {
        case .success: ()
        case let refusal: throw AccessibilityError(refusal, process: process, call: call)
        }
    }
}

extension NSAccessibility.Action {
    public var customName: String? {
        let lines = rawValue.split(separator: "\n", omittingEmptySubsequences: false)
        let prefixes = ["Name:", "Target:", "Selector:"]
        return switch lines.count {
        case prefixes.count where zip(lines, prefixes).allSatisfy({ line, prefix in line.hasPrefix(prefix) }): lines.first.map { String($0.dropFirst(prefixes[0].count)) }
        default: nil
        }
    }
}

extension Dictionary where Key == NSAccessibility.Attribute, Value: AttributeProjecting {
    public var role: NSAccessibility.Role? { text(.role).map(NSAccessibility.Role.init(rawValue:)) }

    public var subrole: NSAccessibility.Subrole? { text(.subrole).map(NSAccessibility.Subrole.init(rawValue:)) }

    public var frame: CGRect? { self[.position]?.geometry.point.flatMap { origin in self[.size]?.geometry.size.map { size in CGRect(origin: origin, size: size) } } }

    public func text(_ attribute: NSAccessibility.Attribute) -> String? {
        switch self[attribute]?.string {
        case let text? where !text.isEmpty: text
        default: nil
        }
    }
}

extension AXUIElement {

    // --- [IDENTITY]

    package var process: pid_t? { Self.reportedProcess(written(pid_t.zero) { pid in unsafe AXUIElementGetPid(self, &pid) }) }

    package var actualProcess: pid_t? { Self.reportedProcess(written(pid_t.zero) { pid in unsafe _AXUIElementGetActualPid?(self, &pid) ?? .notImplemented }) }

    package var drawingWindowID: CGWindowID? { drawingWindow.window }

    package var drawingWindow: (answer: AXError, window: CGWindowID?) { drawingWindow(until: nil) }

    func drawingWindow(until deadline: ContinuousClock.Instant?) -> (answer: AXError, window: CGWindowID?) {
        let (answer, window) = read(kCGNullWindowID, until: deadline) { window in unsafe _AXUIElementGetWindow?(self, &window) ?? .notImplemented }
        return switch (answer, window) {
        case (.success, let window) where window != kCGNullWindowID: (answer, window)
        default: (answer, nil)
        }
    }

    private static func reportedProcess(_ read: (AXError, pid_t)) -> pid_t? {
        switch read {
        case (.success, let pid) where pid > 0: pid
        default: nil
        }
    }

    // --- [ATTRIBUTES]

    package var role: NSAccessibility.Role? { (try? value(.role))?.text.map(NSAccessibility.Role.init(rawValue:)) }

    package var frame: CGRect? { attributes([.position, .size]).values.frame }

    private func read<Value>(_ initial: Value, call: AccessibilityCall = .read, until deadline: ContinuousClock.Instant? = nil, by operation: (inout Value) -> AXError) -> (AXError, Value) {
        (try? readOutcome(initial, call: call, until: deadline, by: operation)) ?? (.failure, initial)
    }

    func readOutcome<Value>(
        _ initial: Value, call: AccessibilityCall = .read, until deadline: ContinuousClock.Instant? = nil, by operation: (inout Value) -> AXError
    ) throws(AccessibilityError) -> (AXError, Value) { try written(initial) { value throws(AccessibilityError) in try ProcessRequests.send(self, call: call, until: deadline) { operation(&value) } } }

    private func readAttribute(_ attribute: NSAccessibility.Attribute, until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> (AXError, CFTypeRef?) {
        try readOutcome(nil, until: deadline) { value in unsafe AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value) }
    }

    func rawAttribute(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> CFTypeRef? {
        let (status, value) = try readAttribute(attribute)
        return try status.answered(value, process: process)
    }

    package func observation(of attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeObservation<AXElementHandle> {
        try observeAttribute(attribute, until: ProcessRequests.deadline, decoding: nil)
    }

    func observeAttribute(
        _ attribute: NSAccessibility.Attribute, until deadline: ContinuousClock.Instant?, decoding: AttributeDecoding?
    ) throws(AccessibilityError) -> AttributeObservation<AXElementHandle> {
        let (status, value) = try readAttribute(attribute, until: deadline)
        return AttributeObservation(answer: status, raw: value, for: attribute, decoding: decoding)
    }

    package func value(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeValue<AXElementHandle>? { try observation(of: attribute).value(process: process) }

    // --- [COLLECTIONS]

    package func element(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AXUIElement? {
        try value(attribute).map { value throws(AccessibilityError) in try value.requiredElement(process: process) }
    }

    package func elements(_ attribute: NSAccessibility.Attribute, in range: Range<Int>? = nil) throws(AccessibilityError) -> [AXUIElement] {
        let observed: AttributeValue<AXElementHandle>? =
            switch range {
            case let range?: try attributeValues(attribute, in: range, requiringValue: false).map(AttributeValue.list(values:))
            case nil: try value(attribute)
            }
        return try observed?.requiredElements(process: process, allowingSingle: !Self.isCollection(attribute)) ?? []
    }

    package func elements(_ attribute: NSAccessibility.Attribute, limit: Int) throws(AccessibilityError) -> (elements: [AXUIElement], truncated: Bool) {
        switch limit {
        case ...0: return ([], (try count(of: attribute) ?? 0) > 0)
        default:
            let objects = try page(attribute, in: 0..<(min(limit, Int.max - 1) + 1), requiringValue: false)?.objects
            let elements = try objects?.prefix(limit).map { raw throws(AccessibilityError) -> AXUIElement in
                switch raw {
                case let value? where CFGetTypeID(value) == AXValueGetTypeID() || CFGetTypeID(value) == CFNullGetTypeID():
                    try (AttributeValue.decode(value) ?? .malformed).requiredElement(process: process)
                case let value?: try AXUIElement.decode(value).required()
                case nil: throw .malformed
                }
            }
            return (elements ?? [], (objects?.count ?? 0) > limit)
        }
    }

    package func windows() throws(AccessibilityError) -> [AXUIElement] {
        let supplementary: [NSAccessibility.Attribute] = [.focusedWindow, .mainWindow]
        let read = attributes([.windows] + supplementary)
        let windows = try read.elements(.windows)
        return try OrderedSet(windows + supplementary.map(read.element).compactMap(\.self)).elements
    }

    func attributeValues(
        _ attribute: NSAccessibility.Attribute, in range: Range<Int>, requiringValue: Bool = true, until deadline: ContinuousClock.Instant? = nil, decoding: AttributeDecoding? = nil
    ) throws(AccessibilityError) -> [AttributeValue<AXElementHandle>]? {
        try page(attribute, in: range, requiringValue: requiringValue, until: deadline).map { values throws(AccessibilityError) in
            decoding?.begin(attribute, value: values)
            return try (AttributeValue<AXElementHandle>.decode(values, decoding: decoding)?.list).required()
        }
    }

    private func page(_ attribute: NSAccessibility.Attribute, in range: Range<Int>, requiringValue: Bool, until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> CFArray? {
        let first =
            switch range.lowerBound {
            case ..<0: throw AccessibilityError(.illegalArgument, process: process)
            default: try slice(attribute, range, until: deadline)
            }
        let read =
            switch first.answer {
            case .illegalArgument where Task.isCancelled: throw AccessibilityError.cancelled
            case .illegalArgument:
                switch try count(of: attribute, until: deadline) {
                case let count? where range.contains(count): try slice(attribute, range.lowerBound..<count, until: deadline)
                default: first
                }
            default: first
            }
        switch (read.answer, read.values) {
        case (.success, let values?) where CFArrayGetCount(values) <= read.count: return values
        case (.success, nil): throw .missing
        case (.success, _): throw .malformed
        case (let answer, _) where requiringValue: throw AccessibilityError(answer, process: process)
        case (let answer, _): return try answer.answered(nil, process: process)
        }
    }

    private func slice(
        _ attribute: NSAccessibility.Attribute, _ range: Range<Int>, until deadline: ContinuousClock.Instant?
    ) throws(AccessibilityError) -> (answer: AXError, values: CFArray?, count: Int) {
        let (answer, values): (AXError, CFArray?) =
            switch range.isEmpty {
            case true: (.success, [] as CFArray)
            case false: try readOutcome(nil, until: deadline) { values in unsafe AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, range.lowerBound, range.count, &values) }
            }
        return (answer, values, range.count)
    }

    func attributeCount(_ attribute: NSAccessibility.Attribute, until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> Int {
        let (answer, count) = try readOutcome(0, until: deadline) { count in unsafe AXUIElementGetAttributeValueCount(self, attribute.rawValue as CFString, &count) }
        try answer.check(process: process)
        switch count {
        case 0..<NSNotFound: return count
        default: throw .malformed
        }
    }

    package func count(of attribute: NSAccessibility.Attribute, until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> Int? {
        do throws(AccessibilityError) { return try attributeCount(attribute, until: deadline) } catch where error.isAbsent { return nil }
    }

    // --- [CAPABILITIES]

    private func copyNames<Name: RawRepresentable<String>>(
        until deadline: ContinuousClock.Instant?, by copy: (inout CFArray?) -> AXError
    ) throws(AccessibilityError) -> Result<[Name], AccessibilityError> {
        let (answer, list) = try readOutcome(nil, until: deadline, by: copy)
        return Result { () throws(AccessibilityError) in
            try answer.check(process: process)
            let names = try ((try list.required(or: .missing)) as? [String]).required()
            return try names.map { name throws(AccessibilityError) in try Name(rawValue: name).required() }
        }
    }

    package func attributeNames(until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> [NSAccessibility.Attribute] { try attributeNameReply(until: deadline).get() }

    func attributeNameReply(until deadline: ContinuousClock.Instant?) throws(AccessibilityError) -> Result<[NSAccessibility.Attribute], AccessibilityError> {
        try copyNames(until: deadline) { list in unsafe AXUIElementCopyAttributeNames(self, &list) }
    }

    package func parameterizedAttributes() throws(AccessibilityError) -> Set<NSAccessibility.ParameterizedAttribute> { try parameterizedAttributes(until: ProcessRequests.deadline) }

    func parameterizedAttributes(until deadline: ContinuousClock.Instant?) throws(AccessibilityError) -> Set<NSAccessibility.ParameterizedAttribute> {
        try Set(copyNames(until: deadline) { list in unsafe AXUIElementCopyParameterizedAttributeNames(self, &list) }.get())
    }

    package func isSettable(_ attribute: NSAccessibility.Attribute, until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> Bool {
        let (status, settable) = try readOutcome(DarwinBoolean(false), until: deadline) { settable in unsafe AXUIElementIsAttributeSettable(self, attribute.rawValue as CFString, &settable) }
        try status.check(process: process)
        return settable.boolValue
    }

    // --- [WRITES]

    package func set(_ attribute: NSAccessibility.Attribute, to value: AttributeValue<AXElementHandle>) throws(AccessibilityError) {
        switch value.accessibility {
        case let encoded?: try writeAttribute(attribute, value: encoded).check(process: process, call: .action)
        case nil: throw AccessibilityError(.illegalArgument, process: process)
        }
    }

    func writeAttribute(_ attribute: NSAccessibility.Attribute, value: CFTypeRef) throws(AccessibilityError) -> AXError {
        try ProcessRequests.send(self, call: .action, until: nil) { AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, value) }
    }

    // --- [PARAMETERIZED_ATTRIBUTES]

    package func answer(to attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef, call: AccessibilityCall = .read) -> (answer: AXError, value: CFTypeRef?) {
        read(nil, call: call) { value in unsafe AXUIElementCopyParameterizedAttributeValue(self, attribute.rawValue as CFString, parameter, &value) }
    }

    package func value(_ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef, call: AccessibilityCall = .read) throws(AccessibilityError) -> CFTypeRef? {
        let (answer, value) = answer(to: attribute, passing: parameter, call: call)
        return try answer.answered(value, process: process, call: call)
    }

    // --- [ACTIONS]

    package func actions() throws(AccessibilityError) -> [NSAccessibility.Action] { try actions(until: ProcessRequests.deadline) }

    func actions(until deadline: ContinuousClock.Instant?) throws(AccessibilityError) -> [NSAccessibility.Action] {
        try copyNames(until: deadline) { list in unsafe AXUIElementCopyActionNames(self, &list) }.get()
    }

    package func actionDescriptions(
        for actions: [NSAccessibility.Action], excluding excluded: Set<NSAccessibility.Action> = [], until deadline: ContinuousClock.Instant? = nil
    ) -> [NSAccessibility.Action: Result<String?, AccessibilityError>] {
        Dictionary(
            uniqueKeysWithValues: OrderedSet(actions).subtracting(excluded).map { action in
                let description = Result { () throws(AccessibilityError) in
                    try ProcessRequests.sample(until: deadline) { () throws(AccessibilityError) in try describedAction(action, until: deadline) }
                }
                return (action, description)
            })
    }

    func describedAction(_ action: NSAccessibility.Action, until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> String? {
        switch action.customName {
        case let name?: return name
        case nil:
            let (answer, value) = try readOutcome(CFString?.none, until: deadline) { value in unsafe AXUIElementCopyActionDescription(self, action.rawValue as CFString, &value) }
            try answer.check(process: process)
            return value.map { $0 as String }
        }
    }

    package func perform(_ action: NSAccessibility.Action) throws(AccessibilityError) { try performAction(action).check(process: process, call: .action) }

    package func performAction(_ action: NSAccessibility.Action) -> AXError { ProcessRequests.submit(self, call: .action) { AXUIElementPerformAction(self, action.rawValue as CFString) } }

    // --- [HIERARCHY]

    package func ancestry(reading requested: [NSAccessibility.Attribute], limit: Int) -> some Sequence<Result<(element: AXUIElement, read: Attributes), AccessibilityError>> {
        let names = requested + [.parent]
        return sequence(state: (next: Result<AXUIElement, AccessibilityError>?.some(.success(self)), seen: Set<AXUIElement>())) {
            state -> Result<(element: AXUIElement, read: Attributes), AccessibilityError>? in
            switch state.next {
            case .success(let element)? where state.seen.insert(element).inserted:
                let read = Result { () throws(AccessibilityError) in try element.attributes(names).answered() }
                let parent = read.flatMap { read in Result { () throws(AccessibilityError) in try read.element(.parent) } }
                state.next =
                    switch (read, parent) {
                    case (.success, .success(let element?)): .success(element)
                    case (.success, .failure(let error)): .failure(error)
                    default: nil
                    }
                return read.map { (element, $0) }
            case .failure(let error)?:
                state.next = nil
                return .failure(error)
            default: return nil
            }
        }.prefix(max(0, limit))
    }

    package func element(at point: CGPoint) throws(AccessibilityError) -> AXUIElement? {
        let (x, y) = (Float(point.x), Float(point.y))
        switch (x.isFinite, y.isFinite) {
        case (true, true):
            let (answer, element) = try readOutcome(AXUIElement?.none) { found in unsafe AXUIElementCopyElementAtPosition(self, x, y, &found) }
            return try answer.answered(element, process: process)
        default: throw AccessibilityError(.illegalArgument, process: process)
        }
    }
}
