public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Foundation
internal import PrivateSPI.Accessibility
package import Privacy

// --- [TYPES] ---------------------------------------------------------------------------

public protocol CoreFoundationType: AnyObject {
    static var typeID: CFTypeID { get }
}

extension CoreFoundationType {
    public static func decode(_ value: CFTypeRef) -> Self? {
        unsafe CFGetTypeID(value) == typeID ? unsafeDowncast(value, to: Self.self) : nil
    }
}

extension AXUIElement: CoreFoundationType {
    public static var typeID: CFTypeID { AXUIElementGetTypeID() }
}

extension AXTextMarker: CoreFoundationType {
    public static var typeID: CFTypeID { AXTextMarkerGetTypeID() }
}

extension AXTextMarkerRange: CoreFoundationType {
    public static var typeID: CFTypeID { AXTextMarkerRangeGetTypeID() }
}

public protocol AXValueContent {
    static var valueType: AXValueType { get }
}

extension CGPoint: AXValueContent {
    public static var valueType: AXValueType { .cgPoint }
}

extension CGSize: AXValueContent {
    public static var valueType: AXValueType { .cgSize }
}

extension CGRect: AXValueContent {
    public static var valueType: AXValueType { .cgRect }
}

extension CFRange: AXValueContent {
    public static var valueType: AXValueType { .cfRange }
}

extension AXError: AXValueContent {
    public static var valueType: AXValueType { .axError }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

public let kAXAttributedDescriptionAttribute = "AXAttributedDescription"
public let kAXChromeAXNodeIdAttribute = "ChromeAXNodeId"
public let kAXLanguageAttribute = "AXLanguage"
public let kAXManualAccessibilityAttribute = "AXManualAccessibility"
public let kAXSelectTextWithCriteriaParameterizedAttribute = "AXSelectTextWithCriteria"
public let kAXSelectTextActivity = "AXSelectTextActivity"
public let kAXSelectTextActivityFindAndReplace = "AXSelectTextActivityFindAndReplace"
public let kAXSelectTextReplacementString = "AXSelectTextReplacementString"
public let kAXSelectTextSearchStrings = "AXSelectTextSearchStrings"
public let kAXVisibleOnlyKey = "AXVisibleOnly"

extension AXMenuItemModifiers {
    public static var function: Self { Self(rawValue: rasm_ax_menu_item_modifier_function_get()) }
}

extension NSAccessibility.Attribute {
    // --- [PRIVATE_SPI]

    public static var contentSize: Self { Self(rawValue: accessibilitySymbol(.attributeContentSize)) }
    public static var enhancedUserInterface: Self { Self(rawValue: accessibilitySymbol(.attributeEnhancedUserInterface)) }
    public static var fullScreen: Self { Self(rawValue: accessibilitySymbol(.attributeFullScreen)) }
    public static var preferredLanguage: Self { Self(rawValue: accessibilitySymbol(.attributePreferredLanguage)) }
    public static var sections: Self { Self(rawValue: accessibilitySymbol(.attributeSections)) }
    public static var supportsEventProcessedNotification: Self { Self(rawValue: accessibilitySymbol(.attributeSupportsEventProcessedNotification)) }
    public static var supportsMainThreadIdleNotification: Self { Self(rawValue: accessibilitySymbol(.attributeSupportsMainThreadIdleNotification)) }
    public static var userInputLabels: Self { Self(rawValue: accessibilitySymbol(.attributeUserInputLabels)) }

    // --- [PUBLIC_ATTRIBUTES]

    public static let valueIncrement = Self(rawValue: kAXValueIncrementAttribute)
    public static let selectedTextMarkerRange = Self(rawValue: kAXSelectedTextMarkerRangeAttribute)
    public static let ariaCurrent = Self(rawValue: kAXARIACurrentAttribute)
    public static let ariaRowCount = Self(rawValue: kAXARIARowCountAttribute)
    public static let ariaPosInSet = Self(rawValue: kAXARIAPosInSetAttribute)
    public static let ariaSetSize = Self(rawValue: kAXARIASetSizeAttribute)
    public static let domIdentifier = Self(rawValue: kAXDOMIdentifierAttribute)
    public static let invalid = Self(rawValue: kAXInvalidAttribute)
    public static let loaded = Self(rawValue: kAXLoadedAttribute)
    public static let loadingProgress = Self(rawValue: kAXLoadingProgressAttribute)
    public static let menuItemCmdChar = Self(rawValue: kAXMenuItemCmdCharAttribute)
    public static let menuItemCmdGlyph = Self(rawValue: kAXMenuItemCmdGlyphAttribute)
    public static let menuItemCmdModifiers = Self(rawValue: kAXMenuItemCmdModifiersAttribute)
    public static let menuItemCmdVirtualKey = Self(rawValue: kAXMenuItemCmdVirtualKeyAttribute)
    public static let menuItemMarkChar = Self(rawValue: kAXMenuItemMarkCharAttribute)
    public static let menuItemPrimaryUIElement = Self(rawValue: kAXMenuItemPrimaryUIElementAttribute)
    public static let valueWraps = Self(rawValue: kAXValueWrapsAttribute)
    public static let manualAccessibility = Self(rawValue: kAXManualAccessibilityAttribute)
    public static let chromeAXNodeId = Self(rawValue: kAXChromeAXNodeIdAttribute)
    public static let attributedDescription = Self(rawValue: kAXAttributedDescriptionAttribute)
    public static let language = Self(rawValue: kAXLanguageAttribute)
    public static let editableAncestor = Self(rawValue: kAXEditableAncestorAttribute)
    public static let hasPopup = Self(rawValue: kAXHasPopupAttribute)
}

extension NSAccessibility.Role {
    public static let dateField = Self(rawValue: kAXDateFieldRole)
    public static let timeField = Self(rawValue: kAXTimeFieldRole)
}

extension NSAccessibility.Subrole {
    public static var segment: Self { Self(rawValue: accessibilitySymbol(.subroleSegment)) }
    public static let applicationAlertDialog = Self(rawValue: kAXApplicationAlertDialogSubrole)
    public static let applicationDialog = Self(rawValue: kAXApplicationDialogSubrole)
}

extension NSAccessibility.Notification {
    // --- [PRIVATE_SPI]

    public static var eventProcessed: Self { Self(rawValue: accessibilitySymbol(.notificationEventProcessed)) }
    public static var focusedTabChanged: Self { Self(rawValue: accessibilitySymbol(.notificationFocusedTabChanged)) }
    public static var mainThreadIdle: Self { Self(rawValue: accessibilitySymbol(.notificationMainThreadIdle)) }
    public static var remoteApplicationElementsAdded: Self { Self(rawValue: accessibilitySymbol(.notificationRemoteApplicationElementsAdded)) }
    public static var remoteApplicationElementsRemoved: Self { Self(rawValue: accessibilitySymbol(.notificationRemoteApplicationElementsRemoved)) }

    // --- [PUBLIC_NOTIFICATIONS]

    public static let menuOpened = Self(rawValue: kAXMenuOpenedNotification)
    public static let menuClosed = Self(rawValue: kAXMenuClosedNotification)
    public static let menuItemSelected = Self(rawValue: kAXMenuItemSelectedNotification)
    public static let elementBusyChanged = Self(rawValue: kAXElementBusyChangedNotification)
    public static let layoutComplete = Self(rawValue: kAXLayoutCompleteNotification)
    public static let loadComplete = Self(rawValue: kAXLoadCompleteNotification)
}

extension NSAccessibility.NotificationUserInfoKey {
    public static var eventSourceProcessID: Self { Self(rawValue: accessibilitySymbol(.userInfoKeyEventSourceProcessID)) }
    public static var eventSourceStateID: Self { Self(rawValue: accessibilitySymbol(.userInfoKeyEventSourceStateID)) }
    public static var eventSourceUserData: Self { Self(rawValue: accessibilitySymbol(.userInfoKeyEventSourceUserData)) }
    public static var remoteApplicationElements: Self { Self(rawValue: accessibilitySymbol(.userInfoKeyRemoteApplicationElements)) }
}

extension NSAccessibility.ParameterizedAttribute {
    public static var scrollToShowDescendant: Self { Self(rawValue: accessibilitySymbol(.parameterizedAttributeScrollToShowDescendant)) }
    public static let textMarkerRangeForUIElement = Self(rawValue: kAXTextMarkerRangeForUIElementParameterizedAttribute)
    public static let indexForTextMarker = Self(rawValue: kAXIndexForTextMarkerParameterizedAttribute)
    public static let textMarkerForIndex = Self(rawValue: kAXTextMarkerForIndexParameterizedAttribute)
    public static let attributedStringForTextMarkerRange = Self(rawValue: kAXAttributedStringForTextMarkerRangeParameterizedAttribute)
    public static let selectTextWithCriteria = Self(rawValue: kAXSelectTextWithCriteriaParameterizedAttribute)
}

public enum AccessibilitySectionKey: Sendable {
    public static var description: String { accessibilitySymbol(.sectionKeyDescription) }
    public static var object: String { accessibilitySymbol(.sectionKeyObject) }
}

private func accessibilitySymbol(_ symbol: AXSymbol) -> String {
    (rasm_ax_symbol_get(symbol) as String?) ?? ""
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct AXWindowAccess: Sendable {
    package var frame: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> CGRect?
    package var role: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> NSAccessibility.Role?
    package var isSettable: @Sendable (NSAccessibility.Attribute, CGWindowID, pid_t) throws(WindowServerError) -> Bool
    package var writeFrameAttribute: @Sendable (NSAccessibility.Attribute, AttributeValue.Scalar, CGWindowID, pid_t) throws(WindowServerError) -> Void
    package var enhancedUserInterface: @Sendable (pid_t) throws(WindowServerError) -> Bool
    package var setEnhancedUserInterface: @Sendable (Bool, pid_t) throws(WindowServerError) -> Void
    package var performRaise: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> Void
    package var performSystemMenuAction: @Sendable (String, CGWindowID, pid_t) throws(WindowServerError) -> Void

    package init(
        frame: @escaping @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> CGRect? = { _, _ in nil },
        role: @escaping @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> NSAccessibility.Role? = { _, _ in nil },
        isSettable: @escaping @Sendable (NSAccessibility.Attribute, CGWindowID, pid_t) throws(WindowServerError) -> Bool = { _, _, _ in false },
        writeFrameAttribute: @escaping @Sendable (NSAccessibility.Attribute, AttributeValue.Scalar, CGWindowID, pid_t) throws(WindowServerError) -> Void = { _, _, _, _ in },
        enhancedUserInterface: @escaping @Sendable (pid_t) throws(WindowServerError) -> Bool = { _ in false },
        setEnhancedUserInterface: @escaping @Sendable (Bool, pid_t) throws(WindowServerError) -> Void = { _, _ in },
        performRaise: @escaping @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> Void = { _, _ in },
        performSystemMenuAction: @escaping @Sendable (String, CGWindowID, pid_t) throws(WindowServerError) -> Void = { _, _, _ in },
    ) {
        self.frame = frame
        self.role = role
        self.isSettable = isSettable
        self.writeFrameAttribute = writeFrameAttribute
        self.enhancedUserInterface = enhancedUserInterface
        self.setEnhancedUserInterface = setEnhancedUserInterface
        self.performRaise = performRaise
        self.performSystemMenuAction = performSystemMenuAction
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXValue {
    public static func encode<Content: AXValueContent & BitwiseCopyable>(_ content: Content) -> AXValue? {
        var structure = content
        return unsafe AXValueCreate(Content.valueType, &structure)
    }

    public func decode<Content: AXValueContent & BitwiseCopyable>(_ zero: Content) -> Content? {
        var content = zero
        return unsafe AXValueGetValue(self, Content.valueType, &content) ? content : nil
    }
}

extension AXUIElement {
    // --- [IDENTITY]

    private static let maxAncestorDepth = 256

    public var process: pid_t? {
        var pid: pid_t = 0
        return unsafe AXUIElementGetPid(self, &pid) == .success ? pid : nil
    }

    public var actualProcess: pid_t? {
        var pid: pid_t = 0
        return unsafe rasm_ax_actual_pid_get(self, &pid) == AXError.success.rawValue ? pid : nil
    }

    public var drawingWindowID: CGWindowID? {
        var windowID: UInt32 = 0
        let status = unsafe rasm_ax_window_id_get(self, &windowID)
        return status == AXError.success.rawValue && windowID != kCGNullWindowID ? CGWindowID(windowID) : nil
    }

    public func setMessagingTimeout(_ seconds: Float) -> AXError {
        AXUIElementSetMessagingTimeout(self, seconds)
    }

    // --- [READS]

    public func rawAttribute(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, value: CFTypeRef?) {
        var value: CFTypeRef?
        let answer: AXError = unsafe AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value)
        return (answer, value)
    }

    public func attributes(
        _ requested: [NSAccessibility.Attribute],
        interning intern: (AXUIElement) -> Int? = { _ in nil },
    ) -> (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue]) {
        var slots: CFArray?
        let error = unsafe AXUIElementCopyMultipleAttributeValues(self, requested.map(\.rawValue) as CFArray, [], &slots)
        guard error == .success else { return (error, [:]) }
        let entries: [(NSAccessibility.Attribute, AttributeValue)] = zip(requested, (slots as? [AnyObject]) ?? []).compactMap { attribute, slot in
            AttributeValue(slot, interning: intern).map { decoded in (attribute, decoded) }
        }
        return (error, Dictionary(entries) { first, _ in first })
    }

    public func attributeNames() -> (answer: AXError, names: [NSAccessibility.Attribute]) {
        var listing: CFArray?
        let error = unsafe AXUIElementCopyAttributeNames(self, &listing)
        return (error, ((listing as? [String]) ?? []).map(NSAccessibility.Attribute.init(rawValue:)))
    }

    public func actions() -> (answer: AXError, actions: [NSAccessibility.Action]) {
        var names: CFArray?
        let error = unsafe AXUIElementCopyActionNames(self, &names)
        return (error, ((names as? [String]) ?? []).map(NSAccessibility.Action.init(rawValue:)))
    }

    public func parameterizedAttributes() -> (answer: AXError, attributes: Set<NSAccessibility.ParameterizedAttribute>) {
        var names: CFArray?
        let error: AXError = unsafe AXUIElementCopyParameterizedAttributeNames(self, &names)
        return (error, Set(((names as? [String]) ?? []).map(NSAccessibility.ParameterizedAttribute.init(rawValue:))))
    }

    public func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) -> (answer: AXError, value: CFTypeRef?) {
        var value: CFTypeRef?
        let error = unsafe AXUIElementCopyParameterizedAttributeValue(self, attribute.rawValue as CFString, parameter, &value)
        return (error, value)
    }

    public func isSettable(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, settable: Bool) {
        var settable: DarwinBoolean = false
        let error = unsafe AXUIElementIsAttributeSettable(self, attribute.rawValue as CFString, &settable)
        return (error, error == .success && settable.boolValue)
    }

    public func writeAttribute(_ attribute: NSAccessibility.Attribute, value: CFTypeRef) -> AXError {
        AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, value)
    }

    public func performAction(_ action: NSAccessibility.Action) -> AXError {
        AXUIElementPerformAction(self, action.rawValue as CFString)
    }

    public func value(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, value: AttributeValue?) {
        let raw = rawAttribute(attribute)
        return (raw.answer, raw.value.flatMap { value in AttributeValue(value) { _ in nil } })
    }

    public var frame: CGRect? {
        let read = attributes([.position, .size])
        guard read.answer == .success else { return nil }
        return read.values.frame
    }

    public var role: NSAccessibility.Role? {
        value(.role).value?.text.map(NSAccessibility.Role.init(rawValue:))
    }

    public var subrole: NSAccessibility.Subrole? {
        value(.subrole).value?.text.map(NSAccessibility.Subrole.init(rawValue:))
    }

    public var parent: AXUIElement? {
        rawAttribute(.parent).value.flatMap(Self.decode)
    }

    public var ancestors: UnfoldSequence<AXUIElement, (next: AXUIElement?, seen: Set<AXUIElement>, depth: Int)> {
        sequence(state: (next: Optional(self), seen: Set([self]), depth: 0)) { state in
            guard let current = state.next else { return nil }
            if state.depth < Self.maxAncestorDepth, let nextParent = current.parent, state.seen.insert(nextParent).inserted {
                state.depth += 1
                state.next = nextParent
            } else {
                state.next = nil
            }
            return current
        }
    }

    public var diagnosticName: String {
        let values = attributes([.roleDescription, .role, .title, .description, .attributedDescription]).values
        let roleName =
            values[.roleDescription]?.text.flatMap { text in text.isEmpty ? nil : text }
            ?? values[.role]?.text
            ?? NSAccessibility.Role.unknown.rawValue
        let label = [values[.title], values[.description], values[.attributedDescription]]
            .lazy
            .compactMap { value in value?.text }
            .first { text in !text.isEmpty }
        return label.map { label in "\(roleName) \(String(reflecting: label))" } ?? roleName
    }

    package func element(
        _ id: Int,
        interning intern: (AXUIElement) -> Int,
    ) -> (answer: AXError, element: AccessibilityElement) {
        let listed = attributeNames()
        let names = listed.names
        let sized: [NSAccessibility.Attribute] = names.contains(.ariaPosInSet) && !names.contains(.ariaSetSize) ? [.ariaSetSize] : []
        let read = listed.answer == .success ? attributes(names.filter { name in name != .rows } + sized, interning: intern) : (answer: listed.answer, values: [:])
        let offered = read.answer == .success ? actions() : nil
        let performable: (answer: AXError, actions: [NSAccessibility.Action]) =
            switch offered {
                case .some((.success, let actions)): (.success, actions)
                case .some((.failure, _)), .some((.attributeUnsupported, _)), .some((.actionUnsupported, _)), .some((.notImplemented, _)): (.success, [])
                case .some((let unanswered, _)): (unanswered, [])
                case .none: (read.answer, [])
            }
        let described = describeActions(performable.actions, initialAnswer: performable.answer)
        let detectedRole = described.answer == .success ? read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:)) : nil
        let writable =
            switch (detectedRole, read.values[.editableAncestor]) {
                case (.some(.textField), _), (.some(.textArea), _), (.some, .some(.element)):
                    isSettable(.value)
                case (.some, _), (.none, _):
                    (answer: AXError.success, settable: false)
            }
        let rowsResult: (answer: AXError, count: Int?) =
            if described.answer == .success, names.contains(.rows) {
                readRowCount()
            } else {
                (.success, nil)
            }
        let windowCandidate: (answer: AXError, window: CGWindowID?) =
            switch detectedRole {
                case .some(.window), .some(.sheet), .some(.drawer), .some(.popover):
                    readWindowCandidate()
                case .some, .none:
                    (.success, nil)
            }
        let finalAnswer: AXError =
            if [writable.answer, rowsResult.answer, windowCandidate.answer].contains(.cannotComplete) {
                .cannotComplete
            } else {
                described.answer
            }
        let built = AccessibilityElement(
            id: id,
            values: read.values,
            actions: performable.actions,
            window: windowCandidate.window,
            descriptions: described.descriptions,
            settable: writable.answer == .success ? writable.settable : nil,
            rows: rowsResult.count,
        )
        return (finalAnswer, built)
    }

    private func readRowCount() -> (answer: AXError, count: Int?) {
        var count: CFIndex = 0
        let answer = unsafe AXUIElementGetAttributeValueCount(self, NSAccessibility.Attribute.rows.rawValue as CFString, &count)
        return (answer, answer == .success ? count : nil)
    }

    private func describeActions(
        _ actions: [NSAccessibility.Action],
        initialAnswer: AXError,
    ) -> (answer: AXError, descriptions: [NSAccessibility.Action: String]) {
        guard initialAnswer == .success else { return (initialAnswer, [:]) }
        let lookups = actions.compactMap { action -> (action: NSAccessibility.Action, answer: AXError, text: String?)? in
            guard action.description == nil else { return nil }
            var text: CFString?
            let answer = unsafe AXUIElementCopyActionDescription(self, action.rawValue as CFString, &text)
            return (action, answer, text as String?)
        }
        let answer: AXError = lookups.contains { entry in entry.answer == .cannotComplete } ? .cannotComplete : initialAnswer
        let descriptions = Dictionary(
            lookups.compactMap { entry -> (NSAccessibility.Action, String)? in
                guard entry.answer == .success, let text = entry.text else { return nil }
                return (entry.action, text)
            },
            uniquingKeysWith: { first, _ in first },
        )
        return (answer, descriptions)
    }

    private func readWindowCandidate() -> (answer: AXError, window: CGWindowID?) {
        var wid: UInt32 = 0
        let status = unsafe rasm_ax_window_id_get(self, &wid)
        let axStatus = AXError(rawValue: status) ?? .cannotComplete
        return (axStatus, axStatus == .success && wid != kCGNullWindowID ? CGWindowID(wid) : nil)
    }

    package func makeFailure(
        _ error: AXError,
        reading attribute: String,
        processName: String? = nil,
        processExited: Bool = false,
        isAction: Bool = false,
        missingAccessibility: PrivacyError? = nil,
    ) -> WindowServerError {
        let subject = processName.map { appName in "\(attribute) of \(appName)" } ?? "\(attribute) of \(diagnosticName)"
        return WindowServerError(
            error,
            subject: subject,
            processExited: processExited,
            isAction: isAction,
            missingAccessibility: missingAccessibility.map { missing in missing as NSError },
        )
    }
}
