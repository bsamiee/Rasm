package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Encoding
internal import MacOSSPI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

package protocol CoreFoundationType: AnyObject { static var typeID: CFTypeID { get } }

extension CoreFoundationType { package static func decode(_ value: CFTypeRef) -> Self? { unsafe CFGetTypeID(value) == typeID ? unsafeDowncast(value, to: Self.self) : nil } }

extension AXUIElement: CoreFoundationType { package static var typeID: CFTypeID { AXUIElementGetTypeID() } }

extension AXTextMarker: CoreFoundationType { package static var typeID: CFTypeID { AXTextMarkerGetTypeID() } }

extension AXTextMarkerRange: CoreFoundationType { package static var typeID: CFTypeID { AXTextMarkerRangeGetTypeID() } }

package protocol AXValueContent { static var valueType: AXValueType { get } }

extension CGPoint: AXValueContent { package static var valueType: AXValueType { .cgPoint } }

extension CGSize: AXValueContent { package static var valueType: AXValueType { .cgSize } }

extension CGRect: AXValueContent { package static var valueType: AXValueType { .cgRect } }

extension CFRange: AXValueContent { package static var valueType: AXValueType { .cfRange } }

extension AXError: AXValueContent { package static var valueType: AXValueType { .axError } }

// --- [CONSTANTS] -----------------------------------------------------------------------

package let kAXSelectTextActivity = "AXSelectTextActivity"
package let kAXSelectTextActivityFindAndReplace = "AXSelectTextActivityFindAndReplace"
package let kAXSelectTextReplacementString = "AXSelectTextReplacementString"
package let kAXSelectTextSearchStrings = "AXSelectTextSearchStrings"
package let kAXVisibleOnlyKey = "AXVisibleOnly"

extension AXMenuItemModifiers { package static let function = Self(rawValue: 1 << 4) }

extension NSAccessibility.Attribute {
    // --- [PRIVATE_SPI]

    package static let attributedDescription = Self(rawValue: "AXAttributedDescription")
    package static let chromeAXNodeId = Self(rawValue: "ChromeAXNodeId")
    package static let contentSize = Self(rawValue: "AXContentSize")
    package static let enhancedUserInterface = Self(rawValue: "AXEnhancedUserInterface")
    package static let fullScreen = Self(rawValue: "AXFullScreen")
    package static let language = Self(rawValue: "AXLanguage")
    package static let manualAccessibility = Self(rawValue: "AXManualAccessibility")
    package static let preferredLanguage = Self(rawValue: "AXPreferredLanguage")
    package static let sections = Self(rawValue: "AXSections")
    package static let supportsEventProcessedNotification = Self(rawValue: "AXSupportsEventProcessedAttribute")
    package static let supportsMainThreadIdleNotification = Self(rawValue: "AXSupportsMainThreadIdleNotification")
    package static let userInputLabels = Self(rawValue: "AXUserInputLabels")

    // --- [PUBLIC_ATTRIBUTES]

    package static let valueIncrement = Self(rawValue: kAXValueIncrementAttribute)
    package static let selectedTextMarkerRange = Self(rawValue: kAXSelectedTextMarkerRangeAttribute)
    package static let ariaCurrent = Self(rawValue: kAXARIACurrentAttribute)
    package static let ariaPosInSet = Self(rawValue: kAXARIAPosInSetAttribute)
    package static let ariaRowCount = Self(rawValue: kAXARIARowCountAttribute)
    package static let ariaSetSize = Self(rawValue: kAXARIASetSizeAttribute)
    package static let domIdentifier = Self(rawValue: kAXDOMIdentifierAttribute)
    package static let invalid = Self(rawValue: kAXInvalidAttribute)
    package static let loaded = Self(rawValue: kAXLoadedAttribute)
    package static let loadingProgress = Self(rawValue: kAXLoadingProgressAttribute)
    package static let menuItemCmdChar = Self(rawValue: kAXMenuItemCmdCharAttribute)
    package static let menuItemCmdGlyph = Self(rawValue: kAXMenuItemCmdGlyphAttribute)
    package static let menuItemCmdModifiers = Self(rawValue: kAXMenuItemCmdModifiersAttribute)
    package static let menuItemCmdVirtualKey = Self(rawValue: kAXMenuItemCmdVirtualKeyAttribute)
    package static let menuItemMarkChar = Self(rawValue: kAXMenuItemMarkCharAttribute)
    package static let menuItemPrimaryUIElement = Self(rawValue: kAXMenuItemPrimaryUIElementAttribute)
    package static let valueWraps = Self(rawValue: kAXValueWrapsAttribute)
    package static let editableAncestor = Self(rawValue: kAXEditableAncestorAttribute)
    package static let hasPopup = Self(rawValue: kAXHasPopupAttribute)
    package static let popupValue = Self(rawValue: kAXPopupValueAttribute)
}

extension NSAccessibility.Role {
    package static let dateField = Self(rawValue: kAXDateFieldRole)
    package static let timeField = Self(rawValue: kAXTimeFieldRole)
}

extension NSAccessibility.Subrole {
    package static let segment = Self(rawValue: "AXSegment")
    package static let applicationAlertDialog = Self(rawValue: kAXApplicationAlertDialogSubrole)
    package static let applicationDialog = Self(rawValue: kAXApplicationDialogSubrole)
}

extension NSAccessibility.Notification {
    // --- [PRIVATE_SPI]

    package static let eventProcessed = Self(rawValue: "AXEventProcessed")
    package static let focusedTabChanged = Self(rawValue: "AXFocusedTabChanged")
    package static let mainThreadIdle = Self(rawValue: "AXMainThreadIdle")
    package static let remoteApplicationElementsAdded = Self(rawValue: "AXRemoteApplicationElementsAdded")
    package static let remoteApplicationElementsRemoved = Self(rawValue: "AXRemoteApplicationElementsRemoved")

    // --- [PUBLIC_NOTIFICATIONS]

    package static let menuOpened = Self(rawValue: kAXMenuOpenedNotification)
    package static let menuClosed = Self(rawValue: kAXMenuClosedNotification)
    package static let menuItemSelected = Self(rawValue: kAXMenuItemSelectedNotification)
    package static let elementBusyChanged = Self(rawValue: kAXElementBusyChangedNotification)
    package static let layoutComplete = Self(rawValue: kAXLayoutCompleteNotification)
    package static let loadComplete = Self(rawValue: kAXLoadCompleteNotification)
}

extension NSAccessibility.NotificationUserInfoKey {
    package static let eventSourceProcessID = Self(rawValue: "AXEventSourceProcessIDKey")
    package static let eventSourceStateID = Self(rawValue: "AXEventSourceStateID")
    package static let eventSourceUserData = Self(rawValue: "AXEventSourceUserDataKey")
    package static let remoteApplicationElements = Self(rawValue: "AXRemoteApplicationElementsKey")
}

extension NSAccessibility.ParameterizedAttribute {
    // --- [PRIVATE_SPI]

    package static let scrollToShowDescendant = Self(rawValue: "AXScrollToShowDescendant")
    package static let selectTextWithCriteria = Self(rawValue: "AXSelectTextWithCriteria")

    // --- [PUBLIC_ATTRIBUTES]

    package static let textMarkerRangeForUIElement = Self(rawValue: kAXTextMarkerRangeForUIElementParameterizedAttribute)
    package static let indexForTextMarker = Self(rawValue: kAXIndexForTextMarkerParameterizedAttribute)
    package static let textMarkerForIndex = Self(rawValue: kAXTextMarkerForIndexParameterizedAttribute)
    package static let attributedStringForTextMarkerRange = Self(rawValue: kAXAttributedStringForTextMarkerRangeParameterizedAttribute)
}

// --- [MODELS] --------------------------------------------------------------------------

package struct AXParameterizedAttribute<Parameter, Value>: Sendable {
    package let name: NSAccessibility.ParameterizedAttribute
    let encode: @Sendable (Parameter) -> CFTypeRef?
    let decode: @Sendable (CFTypeRef) -> Value?

    package init(_ name: NSAccessibility.ParameterizedAttribute, encoding encode: @escaping @Sendable (Parameter) -> CFTypeRef?, decoding decode: @escaping @Sendable (CFTypeRef) -> Value?) {
        (self.name, self.encode, self.decode) = (name, encode, decode)
    }
}

package struct AXElementFacts: Sendable {
    package let names: [NSAccessibility.Attribute]
    package let actions: [NSAccessibility.Action]
    package let descriptions: [NSAccessibility.Action: String]
    package let window: CGWindowID?
}

package struct AXAttributeBatch: Sendable {
    package enum Observation: Sendable {
        case value(AttributeValue)
        case refused(AXError)
        case unanswered
        case malformed

        var isUnanswered: Bool {
            switch self {
            case .refused(.cannotComplete), .unanswered: true
            case .value, .refused, .malformed: false
            }
        }

        var projected: AttributeValue? {
            switch self {
            case .value(let value): value
            case .refused(.noValue), .refused(.attributeUnsupported), .unanswered, .malformed: nil
            case .refused(let answer): .refused(error: .known(answer))
            }
        }
    }

    package struct Slot: Sendable {
        package let attribute: NSAccessibility.Attribute
        package let initial: Observation
        package var recovery: Observation?
        package var observation: Observation { recovery ?? initial }
    }

    package let answer: AXError
    package var slots: [Slot]

    package var values: [NSAccessibility.Attribute: AttributeValue] {
        Dictionary(slots.compactMap { slot in slot.observation.projected.map { value in (slot.attribute, value) } }) { first, _ in first }
    }
}

public struct AccessibilityElement: Identifiable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let id: Tagged<Self, Int>
    package var values: [NSAccessibility.Attribute: AttributeValue]
    package let actions: [NSAccessibility.Action]
    package var window: CGWindowID?
    package let descriptions: [NSAccessibility.Action: String]
    package let settable: Bool?
    package let rows: Int?

    package init(
        id: ID, values: [NSAccessibility.Attribute: AttributeValue] = [:], actions: [NSAccessibility.Action] = [], window: CGWindowID? = nil, descriptions: [NSAccessibility.Action: String] = [:],
        settable: Bool? = nil, rows: Int? = nil
    ) { (self.id, self.values, self.actions, self.window, self.descriptions, self.settable, self.rows) = (id, values, actions, window, descriptions, settable, rows) }

    // --- [QUERIES]

    package func text(_ attribute: NSAccessibility.Attribute) -> String? { values[attribute]?.text.flatMap { text in text.isEmpty ? nil : text } }

    package var role: NSAccessibility.Role? { text(.role).map(NSAccessibility.Role.init(rawValue:)) }

    package var subrole: NSAccessibility.Subrole? { text(.subrole).map(NSAccessibility.Subrole.init(rawValue:)) }

    package var frame: CGRect? { values.frame }

    package var activation: CGPoint? { values[.activationPoint]?.point }

    package var children: [ID] { values[.children]?.elements ?? [] }

    package var sections: [(object: ID, description: String)] {
        (values[.sections]?.list ?? []).compactMap { section in
            section.record.flatMap { fields in fields["SectionObject"]?.element.flatMap { object in fields["SectionDescription"]?.text.map { description in (object, description) } } }
        }
    }

    package var opensPopup: Bool {
        switch (role, values[.hasPopup]) {
        case (.menuBarItem, _), (.popUpButton, _), (.menuButton, _), (_, .bool(value: true)): true
        case (_, _): false
        }
    }
}

extension [NSAccessibility.Attribute: AttributeValue] {
    package var frame: CGRect? {
        switch (self[.position]?.point, self[.size]?.size) {
        case (let origin?, let size?): CGRect(origin: origin, size: size)
        case (_, _): nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func written<Value, Status>(_ initial: Value, by call: (inout Value) -> Status) -> (Status, Value) {
    var value = initial
    let status = call(&value)
    return (status, value)
}

private func names<Name: RawRepresentable<String>>(by copy: (inout CFArray?) -> AXError) -> (AXError, [Name]) {
    let (answer, list) = written(nil, by: copy)
    return (answer, ((list as? [String]) ?? []).compactMap(Name.init(rawValue:)))
}

extension AXValue {
    package static func encode<Content: AXValueContent & BitwiseCopyable>(_ content: Content) -> AXValue? {
        withUnsafePointer(to: content) { structure in unsafe AXValueCreate(Content.valueType, structure) }
    }

    package func decode<Content: AXValueContent & BitwiseCopyable>(_ zero: Content) -> Content? {
        let (decoded, content) = written(zero) { content in unsafe AXValueGetValue(self, Content.valueType, &content) }
        return decoded ? content : nil
    }
}

extension AXUIElement {
    // --- [IDENTITY]

    package var process: pid_t? { Self.answered(written(pid_t.zero) { pid in unsafe AXUIElementGetPid(self, &pid) }) }

    package var actualProcess: pid_t? { if #_hasSymbol(unsafe _AXUIElementGetActualPid) { Self.answered(written(pid_t.zero) { pid in unsafe _AXUIElementGetActualPid(self, &pid) }) } else { nil } }

    package var drawingWindowID: CGWindowID? { drawingWindow.window }

    private var drawingWindow: (answer: AXError, window: CGWindowID?) {
        let (answer, window): (AXError, CGWindowID) =
            if #_hasSymbol(unsafe _AXUIElementGetWindow) { written(kCGNullWindowID) { window in unsafe _AXUIElementGetWindow(self, &window) } } else { (.notImplemented, kCGNullWindowID) }
        return (answer, Self.answered((answer, window)).flatMap { window in window == kCGNullWindowID ? nil : window })
    }

    private static func answered<Value>(_ read: (AXError, Value)) -> Value? { read.0 == .success ? read.1 : nil }

    // --- [READS]

    package func rawAttribute(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, value: CFTypeRef?) {
        written(nil) { value in unsafe AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value) }
    }

    package func value(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, value: AttributeValue?) {
        let (answer, raw) = rawAttribute(attribute)
        return (answer, raw.flatMap { raw in AttributeValue.decode(raw) })
    }

    package func elements(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, elements: [AXUIElement]?) {
        let (answer, raw) = rawAttribute(attribute)
        return (answer, (raw as? [AnyObject]).map { list in list.compactMap(Self.decode) })
    }

    package func attributeBatch(_ requested: [NSAccessibility.Attribute], interning intern: (AXUIElement) -> AccessibilityElement.ID? = { _ in nil }) -> AXAttributeBatch {
        let (answer, slots) =
            requested.isEmpty
            ? (AXError.success, CFArray?.none) : written(CFArray?.none) { slots in unsafe AXUIElementCopyMultipleAttributeValues(self, requested.map(\.rawValue) as CFArray, [], &slots) }
        let returned: [AnyObject] = answer == .success ? (slots as? [AnyObject]) ?? [] : []
        return AXAttributeBatch(
            answer: answer,
            slots: requested.enumerated().map { index, attribute in
                let observation: AXAttributeBatch.Observation =
                    switch (answer, returned.indices.contains(index) ? returned[index] : nil) {
                    case (.success, let raw?): AttributeValue.observe(raw, interning: intern)
                    case (.success, nil), (.cannotComplete, _): .unanswered
                    case (let refused, _): .refused(refused)
                    }
                return AXAttributeBatch.Slot(attribute: attribute, initial: observation)
            })
    }

    package func attributes(
        _ requested: [NSAccessibility.Attribute], interning intern: (AXUIElement) -> AccessibilityElement.ID? = { _ in nil }
    ) -> (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue]) {
        let batch = attributeBatch(requested, interning: intern)
        return (batch.answer, batch.values)
    }

    package func valueCount(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, count: Int) {
        written(0) { count in unsafe AXUIElementGetAttributeValueCount(self, attribute.rawValue as CFString, &count) }
    }

    package func attributeNames() -> (answer: AXError, names: [NSAccessibility.Attribute]) { names { list in unsafe AXUIElementCopyAttributeNames(self, &list) } }

    package func actions() -> (answer: AXError, actions: [NSAccessibility.Action]) { names { list in unsafe AXUIElementCopyActionNames(self, &list) } }

    package func actionDescriptions(for actions: [NSAccessibility.Action]) -> [NSAccessibility.Action: String] {
        Dictionary(
            actions.compactMap { action in
                let (answer, text) = written(CFString?.none) { text in unsafe AXUIElementCopyActionDescription(self, action.rawValue as CFString, &text) }
                return answer == .success ? text.map { text in (action, text as String) } : nil
            }
        ) { first, _ in first }
    }

    package func parameterizedAttributes() -> (answer: AXError, attributes: Set<NSAccessibility.ParameterizedAttribute>) {
        let (answer, attributes): (AXError, [NSAccessibility.ParameterizedAttribute]) = names { list in unsafe AXUIElementCopyParameterizedAttributeNames(self, &list) }
        return (answer, Set(attributes))
    }

    package func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) -> (answer: AXError, value: CFTypeRef?) {
        written(nil) { value in unsafe AXUIElementCopyParameterizedAttributeValue(self, attribute.rawValue as CFString, parameter, &value) }
    }

    package func parameterized<Parameter, Value>(_ attribute: AXParameterizedAttribute<Parameter, Value>, _ parameter: Parameter) -> (answer: AXError, value: Value?) {
        switch attribute.encode(parameter) {
        case let encoded?:
            let read = parameterized(attribute.name, encoded)
            return (read.answer, read.value.flatMap(attribute.decode))
        case nil: return (.illegalArgument, nil)
        }
    }

    package func isSettable(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, settable: Bool) {
        let read = written(DarwinBoolean(false)) { settable in unsafe AXUIElementIsAttributeSettable(self, attribute.rawValue as CFString, &settable) }
        return (read.0, Self.answered(read)?.boolValue ?? false)
    }

    package var role: NSAccessibility.Role? { value(.role).value?.text.map(NSAccessibility.Role.init(rawValue:)) }

    package var frame: CGRect? { attributes([.position, .size]).values.frame }

    // --- [WRITES]

    package func writeAttribute(_ attribute: NSAccessibility.Attribute, value: CFTypeRef) -> AXError { AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, value) }

    package func performAction(_ action: NSAccessibility.Action) -> AXError { AXUIElementPerformAction(self, action.rawValue as CFString) }

    // --- [LINEAGE]

    private static let maxAncestorDepth = 256

    package var parentChain: some Sequence<Result<AXUIElement, WindowServerError>> {
        sequence(first: (link: Result<AXUIElement, WindowServerError>.success(self), seen: Set([self]))) { prior in
            let read = prior.link[case: \.success].map { element in element.rawAttribute(.parent) }
            return switch (read?.answer, read?.value.flatMap(Self.decode)) {
            case (.success?, let parent?) where !prior.seen.contains(parent): (.success(parent), prior.seen.union([parent]))
            case (.success, _), (.attributeUnsupported, _), (.noValue, _), (nil, _): nil
            case (let refused?, _): (.failure(WindowServerError(refused)), prior.seen)
            }
        }.prefix(Self.maxAncestorDepth + 1).lazy.map(\.link)
    }

    package var ancestors: some Sequence<AXUIElement> { parentChain.lazy.compactMap { link in link[case: \.success] } }

    // --- [SNAPSHOTS]

    package var diagnosticName: String {
        let values = attributes([.roleDescription, .role, .title, .description, .attributedDescription]).values
        let role = values[.roleDescription]?.text.flatMap { text in text.isEmpty ? nil : text } ?? values[.role]?.text ?? NSAccessibility.Role.unknown.rawValue
        let label = [values[.title], values[.description], values[.attributedDescription]].lazy.compactMap { value in value?.text }.first { text in !text.isEmpty }
        return label.map { label in "\(role) \(String(reflecting: label))" } ?? role
    }

    package func element(
        _ id: AccessibilityElement.ID, known: AXElementFacts? = nil, reading attributes: (([NSAccessibility.Attribute], Set<NSAccessibility.Attribute>) -> AXAttributeBatch)? = nil,
        interning intern: (AXUIElement) -> AccessibilityElement.ID
    ) -> (answer: AXError, element: AccessibilityElement, facts: AXElementFacts?) {
        let listed = known.map { known in (answer: AXError.success, names: known.names) } ?? attributeNames()
        let sized: [NSAccessibility.Attribute] = listed.names.contains(.ariaPosInSet) && !listed.names.contains(.ariaSetSize) ? [.ariaSetSize] : []
        let requested = listed.names.filter { name in name != .rows } + sized
        let read: AXAttributeBatch =
            switch listed.answer {
            case .success: attributes.map { read in read(requested, Set(listed.names)) } ?? attributeBatch(requested, interning: intern)
            case let refused: AXAttributeBatch(answer: refused, slots: [])
            }
        let values = read.values
        let performable = read.answer == .success ? known.map { known in (answer: AXError.success, actions: known.actions) } ?? actions() : (answer: read.answer, actions: [])
        let described = known?.descriptions ?? actionDescriptions(for: performable.actions.filter { action in action.description == action.rawValue })
        let role = values[.role]?.text.map(NSAccessibility.Role.init(rawValue:))
        let writable: (answer: AXError, settable: Bool) =
            switch (role, values[.editableAncestor]) {
            case (.textField, _), (.textArea, _), (_?, .element): isSettable(.value)
            case (_?, _), (nil, _): (.success, false)
            }
        let rows: (answer: AXError, count: Int)? = read.answer == .success && listed.names.contains(.rows) ? valueCount(.rows) : nil
        let window: (answer: AXError, window: CGWindowID?) =
            switch (known, role) {
            case (let known?, _): (.success, known.window)
            case (nil, .window), (nil, .sheet), (nil, .drawer), (nil, .popover): drawingWindow
            case (nil, _?), (nil, nil): (.success, nil)
            }
        let answers: [AXError] = [listed.answer, read.answer, performable.answer, window.answer]
        let settled: Bool = answers.allSatisfy { (answer: AXError) -> Bool in answer == AXError.success }
        let facts: AXElementFacts? = settled ? AXElementFacts(names: listed.names, actions: performable.actions, descriptions: described, window: window.window) : nil
        return (
            read.answer,
            AccessibilityElement(
                id: id, values: values, actions: performable.actions, window: window.window, descriptions: described, settable: writable.answer == .success ? writable.settable : nil,
                rows: rows.flatMap { rows in rows.answer == .success ? rows.count : nil }),
            facts
        )
    }
}
