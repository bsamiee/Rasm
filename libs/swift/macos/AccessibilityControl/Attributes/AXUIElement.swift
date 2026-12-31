public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

protocol AXValueContent { static var valueType: AXValueType { get } }

protocol CoreFoundationType: AnyObject { static var typeID: CFTypeID { get } }

extension CoreFoundationType { static func decode(_ value: CFTypeRef) -> Self? { CFGetTypeID(value) == typeID ? unsafe unsafeDowncast(value, to: Self.self) : nil } }

@MemberwiseInit(.package) package struct AXElementHandle: Hashable, Sendable { @Init(label: "_") package let element: AXUIElement }

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    public static let endTextMarker = Self(rawValue: kAXEndTextMarkerAttribute)
    public static let enhancedUserInterface = ax_enhanced_user_interface_attribute()
    public static let fullScreen = ax_full_screen_attribute()
    public static let hasPopup = Self(rawValue: kAXHasPopupAttribute)
    public static let invalid = Self(rawValue: kAXInvalidAttribute)
    public static let loaded = Self(rawValue: kAXLoadedAttribute)
    public static let loadingProgress = Self(rawValue: kAXLoadingProgressAttribute)
    public static let manualAccessibility = Self(rawValue: "AXManualAccessibility")
    public static let markedTextMarkerRange = Self(rawValue: kAXTextInputMarkedTextMarkerRangeAttribute)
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
    public static let startTextMarker = Self(rawValue: kAXStartTextMarkerAttribute)
    public static let supportsEventProcessedNotification = ax_supports_event_processed_attribute()
    public static let supportsMainThreadIdleNotification = ax_supports_main_thread_idle_attribute()
    public static let userInputLabels = ax_user_input_labels_attribute()
    public static let valueIncrement = Self(rawValue: kAXValueIncrementAttribute)
    public static let valueWraps = Self(rawValue: kAXValueWrapsAttribute)
}

extension NSAccessibility.ParameterizedAttribute {
    public static let attributedStringForTextMarkerRange = Self(rawValue: kAXAttributedStringForTextMarkerRangeParameterizedAttribute)
    public static let boundsForTextMarkerRange = Self(rawValue: kAXBoundsForTextMarkerRangeParameterizedAttribute)
    public static let indexForTextMarker = Self(rawValue: kAXIndexForTextMarkerParameterizedAttribute)
    public static let lengthForTextMarkerRange = Self(rawValue: kAXLengthForTextMarkerRangeParameterizedAttribute)
    public static let lineForTextMarker = Self(rawValue: kAXLineForTextMarkerParameterizedAttribute)
    public static let scrollToShowDescendant = ax_scroll_to_show_descendant_attribute()
    public static let selectTextWithCriteria = Self(rawValue: "AXSelectTextWithCriteria")
    public static let stringForTextMarkerRange = Self(rawValue: kAXStringForTextMarkerRangeParameterizedAttribute)
    public static let textMarkerForIndex = Self(rawValue: kAXTextMarkerForIndexParameterizedAttribute)
    public static let textMarkerRangeForLine = Self(rawValue: kAXTextMarkerRangeForLineParameterizedAttribute)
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

extension NSAccessibility.Action {
    public var customName: String? {
        let lines = rawValue.split(separator: "\n", omittingEmptySubsequences: false)
        let prefixes = ["Name:", "Target:", "Selector:"]
        let isCustom = lines.count == prefixes.count && zip(lines, prefixes).allSatisfy { line, prefix in line.hasPrefix(prefix) }
        return isCustom ? lines.first.map { String($0.dropFirst(prefixes[0].count)) } : nil
    }
}

func written<Value, Status, Failure: Error>(_ initial: Value, by call: (inout Value) throws(Failure) -> Status) throws(Failure) -> (Status, Value) {
    var value = initial
    let status = try call(&value)
    return (status, value)
}

extension AXTextMarker: CoreFoundationType { static var typeID: CFTypeID { AXTextMarkerGetTypeID() } }
extension AXTextMarkerRange: CoreFoundationType { static var typeID: CFTypeID { AXTextMarkerRangeGetTypeID() } }
extension AXUIElement: CoreFoundationType { static var typeID: CFTypeID { AXUIElementGetTypeID() } }
extension AXValue: CoreFoundationType { static var typeID: CFTypeID { AXValueGetTypeID() } }
extension CFArray: CoreFoundationType { static var typeID: CFTypeID { CFArrayGetTypeID() } }

extension AXError: AXValueContent { static var valueType: AXValueType { .axError } }
extension CFRange: AXValueContent { static var valueType: AXValueType { .cfRange } }
extension CGPoint: AXValueContent { static var valueType: AXValueType { .cgPoint } }
extension CGRect: AXValueContent { static var valueType: AXValueType { .cgRect } }
extension CGSize: AXValueContent { static var valueType: AXValueType { .cgSize } }

extension AXValue {
    static func encode<Content: AXValueContent & BitwiseCopyable>(_ content: Content) -> AXValue? { withUnsafePointer(to: content) { structure in unsafe AXValueCreate(Content.valueType, structure) } }

    func decode<Content: AXValueContent & BitwiseCopyable>(_ zero: Content, accepting valid: (Content) -> Bool = { _ in true }) -> Content? {
        let (isDecoded, content) = written(zero) { content in unsafe AXValueGetValue(self, Content.valueType, &content) }
        return isDecoded && valid(content) ? content : nil
    }
}

extension AXUIElement {
    func readOutcome<Value>(
        _ initial: Value, call: AccessibilityCall = .read, until deadline: ContinuousClock.Instant? = nil, by operation: (inout Value) -> AXError
    ) throws(AccessibilityError) -> (AXError, Value) { try written(initial) { value throws(AccessibilityError) in try ProcessRequests.send(self, call: call, until: deadline) { operation(&value) } } }

    private func copyNames<Name: RawRepresentable<String>>(by copy: (inout CFArray?) -> AXError) throws(AccessibilityError) -> [Name] {
        let (answer, list) = try readOutcome(nil, by: copy)
        try answer.check()
        let names = try (list.required(or: .missing) as? [String]).required()
        return try names.map { name throws(AccessibilityError) in try Name(rawValue: name).required() }
    }

    // --- [IDENTITY]

    package var process: pid_t? { Self.reportedProcess(written(pid_t.zero) { pid in unsafe AXUIElementGetPid(self, &pid) }) }
    package var actualProcess: pid_t? { Self.reportedProcess(written(pid_t.zero) { pid in unsafe _AXUIElementGetActualPid?(self, &pid) ?? .notImplemented }) }

    package func drawingWindow(until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> CGWindowID? {
        let (answer, window) = try readOutcome(kCGNullWindowID, until: deadline) { window in unsafe _AXUIElementGetWindow?(self, &window) ?? .notImplemented }
        try answer.check()
        return window == kCGNullWindowID ? nil : window
    }

    private static func reportedProcess(_ read: (status: AXError, pid: pid_t)) -> pid_t? { read.status == .success && read.pid > 0 ? read.pid : nil }

    // --- [ATTRIBUTES]

    package var role: NSAccessibility.Role? {
        get throws(AccessibilityError) { try value(.role).map { value throws(AccessibilityError) in try NSAccessibility.Role(rawValue: value.text.required()) } }
    }

    package var frame: CGRect? {
        get throws(AccessibilityError) {
            let read = try attributes([.position, .size]).answered()
            let origin = try read.value(.position).map { value throws(AccessibilityError) in try value.point.required() }
            let size = try read.value(.size).map { value throws(AccessibilityError) in try value.size.required() }
            return origin.flatMap { origin in size.map { CGRect(origin: origin, size: $0) } }
        }
    }

    package func observation(of attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeObservation<AXElementHandle> { try observeField(attribute, decoding: .init()).observation }
    package func value(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeValue<AXElementHandle>? { try observation(of: attribute).value() }

    func observeField(_ attribute: NSAccessibility.Attribute, decoding: AttributeDecoding) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
        let (status, value) = try readAttribute(attribute)
        return .init(attribute, answer: status, raw: value, decoding: decoding)
    }

    func rawAttribute(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> CFTypeRef? {
        let (status, value) = try readAttribute(attribute)
        return try status.answered(value)
    }

    private func readAttribute(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> (AXError, CFTypeRef?) {
        try readOutcome(nil) { value in unsafe AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value) }
    }

    // --- [COLLECTIONS]

    package func element(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AXUIElement? {
        try value(attribute).map { value throws(AccessibilityError) in try value.reference.get().element }
    }

    package func elements(_ attribute: NSAccessibility.Attribute, in range: Range<Int>? = nil) throws(AccessibilityError) -> [AXUIElement] {
        let observed =
            switch range {
            case let range?: try page(attribute, in: range).observation.offeredValue()
            case nil: try value(attribute)
            }
        return try observed?.requiredElements(allowingSingle: !Self.isCollection(attribute)) ?? []
    }

    package func elements(_ attribute: NSAccessibility.Attribute, limit: Int) throws(AccessibilityError) -> (elements: [AXUIElement], truncated: Bool) {
        let page = try elementSlots(attribute, limit: limit)
        return (try page.slots.map { slot throws(AccessibilityError) in try slot.get().element }, page.truncated)
    }

    func elementSlots(_ attribute: NSAccessibility.Attribute, limit: Int) throws(AccessibilityError) -> (slots: [Result<AXElementHandle, AccessibilityError>], truncated: Bool) {
        switch limit {
        case ...0: return ([], (try count(of: attribute) ?? 0) > 0)
        default:
            let items = try page(attribute, in: 0..<(min(limit, Int.max - 1) + 1)).observation.offeredValue()?.list ?? []
            return (items.prefix(limit).map(\.reference), items.count > limit)
        }
    }

    package func windows() throws(AccessibilityError) -> ElementSnapshot<AXElementHandle> { try snapshot(requesting: .init(attributes: [.windows, .focusedWindow, .mainWindow])).element }

    package func count(of attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> Int? {
        do throws(AccessibilityError) { return try attributeCount(attribute) } catch where error.isAbsent { return nil }
    }

    func attributeCount(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> Int {
        let (answer, count) = try readOutcome(0) { count in unsafe AXUIElementGetAttributeValueCount(self, attribute.rawValue as CFString, &count) }
        try answer.check()
        try AccessibilityError.require((0..<NSNotFound).contains(count), .malformed)
        return count
    }

    func page(_ attribute: NSAccessibility.Attribute, in range: Range<Int>, decoding: AttributeDecoding = .init()) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
        func slice(to end: Int) throws(AccessibilityError) -> (answer: AXError, values: CFArray?, count: Int) {
            let count = end - range.lowerBound
            let (answer, values): (AXError, CFArray?) =
                switch count {
                case 0: (.success, [] as CFArray)
                default: try readOutcome(nil) { values in unsafe AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, range.lowerBound, count, &values) }
                }
            return (answer, values, count)
        }
        try AccessibilityError.require(range.lowerBound >= 0, .accessibility(AccessibilityStatus(.illegalArgument)))
        let first = try slice(to: range.upperBound)
        let total = first.answer == .illegalArgument ? try count(of: attribute) : nil
        let read =
            switch total {
            case let count? where range.contains(count): try slice(to: count)
            default: first
            }
        let isSurplus = read.values.map { CFArrayGetCount($0) > read.count } == true
        let field = ElementSnapshot<AXElementHandle>.Field(attribute, answer: read.answer, raw: read.values, decoding: decoding)
        return .init(name: attribute, observation: isSurplus ? .malformed : field.observation, count: total, offset: range.lowerBound, truncated: field.truncated)
    }

    // --- [CAPABILITIES]

    package func isSettable(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> Bool {
        let (status, settable) = try readOutcome(DarwinBoolean(false)) { settable in unsafe AXUIElementIsAttributeSettable(self, attribute.rawValue as CFString, &settable) }
        try status.check()
        return settable.boolValue
    }

    func attributeNames() throws(AccessibilityError) -> [NSAccessibility.Attribute] { try copyNames { list in unsafe AXUIElementCopyAttributeNames(self, &list) } }

    func parameterizedAttributes() throws(AccessibilityError) -> Set<NSAccessibility.ParameterizedAttribute> {
        try Set(copyNames { list in unsafe AXUIElementCopyParameterizedAttributeNames(self, &list) })
    }

    // --- [WRITES]

    package func set(_ attribute: NSAccessibility.Attribute, to value: AttributeValue<AXElementHandle>) throws(AccessibilityError) {
        try write(attribute, value.accessibility.required(or: .accessibility(AccessibilityStatus(.illegalArgument))))
    }

    func write(_ attribute: NSAccessibility.Attribute, _ value: CFTypeRef) throws(AccessibilityError) {
        try ProcessRequests.send(self, call: .action) { AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, value) }.check(call: .action)
    }

    // --- [PARAMETERIZED_ATTRIBUTES]

    func answer(to attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef, call: AccessibilityCall = .read) throws(AccessibilityError) -> (answer: AXError, value: CFTypeRef?)
    { try readOutcome(nil, call: call) { value in unsafe AXUIElementCopyParameterizedAttributeValue(self, attribute.rawValue as CFString, parameter, &value) } }

    func value(_ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef, call: AccessibilityCall = .read) throws(AccessibilityError) -> CFTypeRef? {
        let (answer, value) = try self.answer(to: attribute, passing: parameter, call: call)
        return try answer.answered(value, call: call)
    }

    func projectedValue<Value>(
        _ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef, decoding decode: (CFTypeRef) throws(AccessibilityError) -> Value?
    ) throws(AccessibilityError) -> Value? { try value(attribute, passing: parameter).map { raw throws(AccessibilityError) in try decode(raw).required() } }

    func projectedValue<Value>(
        _ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef, projecting project: (AttributeValue<AXElementHandle>) -> Value?
    ) throws(AccessibilityError) -> Value? {
        try projectedValue(attribute, passing: parameter, decoding: { raw throws(AccessibilityError) in try project(AttributeValue.observe(raw).requiredValue()) })
    }

    // --- [ACTIONS]

    package func actions() throws(AccessibilityError) -> [NSAccessibility.Action] { try copyNames { list in unsafe AXUIElementCopyActionNames(self, &list) } }

    func description(of action: NSAccessibility.Action) throws(AccessibilityError) -> String? {
        switch action.customName {
        case let name?: return name
        case nil:
            let (answer, value) = try readOutcome(CFString?.none) { value in unsafe AXUIElementCopyActionDescription(self, action.rawValue as CFString, &value) }
            try answer.check()
            return value.map { $0 as String }
        }
    }

    package func perform(_ action: NSAccessibility.Action) throws(AccessibilityError) { try performAction(action).check(call: .action) }

    package func performAction(_ action: NSAccessibility.Action) throws(AccessibilityError) -> AXError {
        try ProcessRequests.send(self, call: .action) { AXUIElementPerformAction(self, action.rawValue as CFString) }
    }

    // --- [HIT_TESTING]

    func element(at point: CGPoint) throws(AccessibilityError) -> AXUIElement? {
        let (answer, element) = try readOutcome(AXUIElement?.none) { found in unsafe AXUIElementCopyElementAtPosition(self, Float(point.x), Float(point.y), &found) }
        return try answer.answered(element)
    }
}
