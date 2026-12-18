package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Encoding
internal import MacOSSPI
internal import OrderedCollections
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

package protocol CoreFoundationType: AnyObject { static var typeID: CFTypeID { get } }

extension CoreFoundationType { package static func decode(_ value: CFTypeRef) -> Self? { unsafe CFGetTypeID(value) == typeID ? unsafeDowncast(value, to: Self.self) : nil } }

extension AXUIElement: CoreFoundationType { package static var typeID: CFTypeID { AXUIElementGetTypeID() } }

package struct AXElementHandle: Hashable, Sendable {
    package let element: AXUIElement

    package init(_ element: AXUIElement) { self.element = element }
}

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
    package static let stringForTextMarkerRange = Self(rawValue: kAXStringForTextMarkerRangeParameterizedAttribute)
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

package struct AXElementRequest: Equatable, Sendable {
    package static let standardAttributes: [NSAccessibility.Attribute] = [
        .role, .subrole, .roleDescription, .identifier, .domIdentifier, .chromeAXNodeId, .title, .description, .attributedDescription, .filename, .help, .userInputLabels, .url, .position, .size,
        .activationPoint, .parent, .children, .childrenInNavigationOrderAttribute, .window, .topLevelUIElement, .titleUIElement, .linkedUIElements, .sections, .tabs, .value, .enabled, .focused,
        .selected, .expanded, .disclosing, .alternateUIVisible, .edited, .required, .invalid, .ariaCurrent, .hasPopup, .popupValue, .editableAncestor, .minValue, .maxValue, .valueIncrement,
        .valueWraps, .allowedValues, .sortDirection, .document, .modal, .fullScreen, .minimized, .loaded, .loadingProgress, .defaultButton, .cancelButton, .closeButton, .minimizeButton, .zoomButton,
        .fullScreenButton, .columns, .visibleColumns, .visibleRows, .visibleChildren, .header, .columnIndexRange, .disclosedByRow, .disclosureLevel, .index, .ariaPosInSet, .contentSize,
        .horizontalScrollBar, .verticalScrollBar, .placeholderValue, .selectedText, .selectedTextRange, .selectedTextRanges, .visibleCharacterRange, .numberOfCharacters, .insertionPointLineNumber,
        .menuItemCmdChar, .menuItemCmdGlyph, .menuItemCmdModifiers, .menuItemCmdVirtualKey, .menuItemMarkChar, .menuItemPrimaryUIElement
    ]

    private static let actionOnlyAttributes: Set<NSAccessibility.Attribute> = [.chromeAXNodeId, .activationPoint, .editableAncestor, .allowedValues, .selectedText]

    private static let treeAttributes: [NSAccessibility.Attribute] = standardAttributes.filter { attribute in !actionOnlyAttributes.contains(attribute) }

    private static let nonLeafAttributes: Set<NSAccessibility.Attribute> = [
        .childrenInNavigationOrderAttribute, .window, .topLevelUIElement, .document, .fullScreen, .minimized, .loaded, .loadingProgress, .defaultButton, .cancelButton, .closeButton, .minimizeButton,
        .zoomButton, .fullScreenButton, .visibleColumns, .visibleRows, .visibleChildren, .menuItemCmdChar, .menuItemCmdGlyph, .menuItemCmdModifiers, .menuItemCmdVirtualKey, .menuItemMarkChar,
        .menuItemPrimaryUIElement
    ]

    private static let leafAttributes: [NSAccessibility.Attribute] = treeAttributes.filter { attribute in !nonLeafAttributes.contains(attribute) }

    private static let applicationAttributes: [NSAccessibility.Attribute] = [
        .role, .title, .windows, .menuBar, .extrasMenuBar, .focusedUIElement, .focusedWindow, .frontmost, .hidden, .languageAttribute, .preferredLanguage
    ]

    private static let windowHeaderAttributes: [NSAccessibility.Attribute] = [
        .role, .subrole, .identifier, .domIdentifier, .title, .description, .attributedDescription, .document, .parent, .window, .modal, .fullScreen, .minimized, .position, .size
    ]

    private static let menuAttributes: [NSAccessibility.Attribute] = [
        .role, .subrole, .roleDescription, .identifier, .title, .description, .attributedDescription, .help, .userInputLabels, .position, .size, .parent, .children,
        .childrenInNavigationOrderAttribute, .linkedUIElements, .modal, .value, .enabled, .focused, .selected, .expanded, .alternateUIVisible, .hasPopup, .popupValue, .menuItemCmdChar,
        .menuItemCmdGlyph, .menuItemCmdModifiers, .menuItemCmdVirtualKey, .menuItemMarkChar, .menuItemPrimaryUIElement
    ]

    private static let roleScopedAttributes: [(attributes: Set<NSAccessibility.Attribute>, roles: Set<NSAccessibility.Role>)] = [
        ([.document, .fullScreen, .minimized, .defaultButton, .cancelButton, .closeButton, .minimizeButton, .zoomButton, .fullScreenButton], [.window, .sheet, .drawer, .popover, .unknown]),
        ([.loaded, .loadingProgress], [.webAreaRole, .group, .unknown]),
        ([.menuItemCmdChar, .menuItemCmdGlyph, .menuItemCmdModifiers, .menuItemCmdVirtualKey, .menuItemMarkChar, .menuItemPrimaryUIElement], [.menuItem, .menuBarItem, .unknown]),
        ([.contentSize, .horizontalScrollBar, .verticalScrollBar], [.scrollArea, .unknown]), ([.tabs], [.tabGroup, .unknown]),
        ([.columns, .visibleColumns, .visibleRows, .visibleChildren, .sortDirection], [.table, .outline, .list, .browser, .grid, .column, .button, .cell, .group, .unknown]),
        ([.header, .columnIndexRange, .disclosedByRow, .disclosureLevel, .index], [.table, .outline, .list, .browser, .grid, .column, .row, .cell, .disclosureTriangle, .group, .unknown]),
        (
            [.placeholderValue, .selectedText, .selectedTextRange, .selectedTextRanges, .visibleCharacterRange, .numberOfCharacters, .insertionPointLineNumber],
            [.textField, .textArea, .comboBox, .dateField, .timeField, .dateTimeAreaRole, .staticText, .webAreaRole, .group, .unknown]
        ),
        (
            [.minValue, .maxValue, .valueIncrement, .valueWraps],
            [.slider, .incrementor, .valueIndicator, .levelIndicator, .progressIndicator, .busyIndicator, .relevanceIndicator, .splitter, .scrollBar, .textField, .comboBox, .button, .group, .unknown]
        ), ([.windows, .menuBar, .extrasMenuBar, .focusedUIElement, .focusedWindow, .frontmost, .hidden], [.application])
    ]

    package static let standard = Self()
    package static let tree = Self(attributes: treeAttributes, includeSettableValue: false)
    package static let leaf = Self(attributes: leafAttributes, includeActions: true, includeSettableValue: false, includeRowCount: true, includeWindowID: false)
    package static let application = Self(attributes: applicationAttributes, includeActions: false, includeSettableValue: false, includeRowCount: false, includeWindowID: false)
    package static let windowHeader = Self(attributes: windowHeaderAttributes, includeActions: false, includeSettableValue: false, includeRowCount: false, includeWindowID: true)
    package static let menu = Self(attributes: menuAttributes, includeActions: true, includeSettableValue: false, includeRowCount: false, includeWindowID: true)

    package let attributes: [NSAccessibility.Attribute]
    package let includeActions: Bool
    package let includeSettableValue: Bool
    package let includeRowCount: Bool
    package let includeWindowID: Bool

    package init(
        attributes: [NSAccessibility.Attribute] = Self.standardAttributes, includeActions: Bool = true, includeSettableValue: Bool = true, includeRowCount: Bool = true, includeWindowID: Bool = true
    ) {
        (self.attributes, self.includeActions, self.includeSettableValue, self.includeRowCount, self.includeWindowID) = (
            Array(OrderedSet(attributes)), includeActions, includeSettableValue, includeRowCount, includeWindowID
        )
    }

    package func attributes(for role: NSAccessibility.Role?) -> [NSAccessibility.Attribute] {
        switch role {
        case nil: attributes
        case let known?: attributes.filter { attribute in Self.roleScopedAttributes.first { rule in rule.attributes.contains(attribute) }.map { rule in rule.roles.contains(known) } ?? true }
        }
    }
}

package struct AXElementRead: Sendable {
    package let element: AccessibilityElement
    package let handles: [AXUIElement]
}

package struct AXElementFacts: Equatable, Sendable {
    package let role: NSAccessibility.Role?
    package let actions: [NSAccessibility.Action]
    package let descriptions: [NSAccessibility.Action: String]
    package let window: CGWindowID?

    package init(role: NSAccessibility.Role? = nil, actions: [NSAccessibility.Action] = [], descriptions: [NSAccessibility.Action: String] = [:], window: CGWindowID? = nil) {
        (self.role, self.actions, self.descriptions, self.window) = (role, actions, descriptions, window)
    }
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
            case .refused(let answer) where answer.isAbsent: nil
            case .unanswered, .malformed: nil
            case .refused(let answer): .refused(error: .known(answer))
            }
        }
    }

    package struct Slot: Sendable {
        package let attribute: NSAccessibility.Attribute
        package let observation: Observation
    }

    package let answer: AXError
    package let slots: [Slot]
    package let handles: [AXUIElement]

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

extension AXError {
    package var isAbsent: Bool {
        switch self {
        case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .actionUnsupported, .notImplemented: true
        default: false
        }
    }

    package func answered<Value>(_ value: Value?, process: pid_t?, call: AccessibilityCall = .read) throws(WindowServerError) -> Value? {
        switch self {
        case .success: value
        case let absent where absent.isAbsent: nil
        case let refused: throw WindowServerError(refused, process: process, call: call)
        }
    }
}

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

    package func elements(_ attribute: NSAccessibility.Attribute, in range: Range<Int>) -> (answer: AXError, elements: [AXUIElement]) {
        let slice = { (span: Range<Int>) -> (answer: AXError, elements: [AXUIElement]) in
            let (answer, raw) = written(CFArray?.none) { values in unsafe AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, span.lowerBound, span.count, &values) }
            return (answer, answer == .success ? ((raw as? [AnyObject]) ?? []).compactMap(Self.decode) : [])
        }
        switch range.isEmpty || range.lowerBound < 0 ? nil : range {
        case nil: return (.success, [])
        case let requested?:
            let first = slice(requested)
            return switch first.answer {
            case .success: first
            case let absent where absent.isAbsent: (first.answer, [])
            case .illegalArgument:
                switch valueCount(attribute) {
                case (.success, let count) where requested.lowerBound >= count: (.success, [])
                case (.success, let count): slice(requested.clamped(to: 0..<count))
                case (let refused, _): (refused, [])
                }
            default: (first.answer, [])
            }
        }
    }

    package func elementPage(_ attribute: NSAccessibility.Attribute, limit: Int) -> (answer: AXError, elements: [AXUIElement], truncated: Bool) {
        switch limit {
        case ..<0: return (.success, [], false)
        case 0:
            return switch valueCount(attribute) {
            case (.success, let count): (.success, [], count > 0)
            case (let absent, _) where absent.isAbsent: (.success, [], false)
            case (let refused, _): (refused, [], false)
            }
        default:
            let requested = limit == .max ? limit : limit + 1
            let page = elements(attribute, in: 0..<requested)
            return switch page.answer {
            case .success: (.success, Array(page.elements.prefix(limit)), page.elements.count > limit)
            default: (page.answer, [], false)
            }
        }
    }

    package func attributeBatch(_ requested: [NSAccessibility.Attribute]) -> AXAttributeBatch {
        let unique = Array(OrderedSet(requested))
        let copy = { (attributes: [NSAccessibility.Attribute]) -> (answer: AXError, raw: CFArray?) in
            attributes.isEmpty
                ? (AXError.success, CFArray?.none) : written(CFArray?.none) { slots in unsafe AXUIElementCopyMultipleAttributeValues(self, attributes.map(\.rawValue) as CFArray, [], &slots) }
        }
        let initial = copy(unique)
        let advertised: [NSAccessibility.Attribute]? =
            switch initial.answer {
            case .failure, .attributeUnsupported, .illegalArgument:
                switch attributeNames() {
                case (.success, let names): names
                case (_, _): nil
                }
            default: nil
            }
        let resolved: (answer: AXError, fetched: [NSAccessibility.Attribute], raw: CFArray?) =
            advertised.map { (names: [NSAccessibility.Attribute]) -> (answer: AXError, fetched: [NSAccessibility.Attribute], raw: CFArray?) in
                let supported = unique.filter(Set(names).contains)
                let narrowed = copy(supported)
                return (narrowed.answer, supported, narrowed.raw)
            } ?? (initial.answer, unique, initial.raw)
        let returned: [AnyObject] = resolved.answer == .success ? (resolved.raw as? [AnyObject]) ?? [] : []
        let handles = OrderedSet([self] + returned.flatMap(Self.referenced(in:)))
        let observations = Dictionary(
            uniqueKeysWithValues: resolved.fetched.enumerated().map { index, attribute in
                let observation: AXAttributeBatch.Observation =
                    switch (resolved.answer, returned.indices.contains(index) ? returned[index] : nil) {
                    case (.success, let raw?): AttributeValue.observe(raw) { element in handles.firstIndex(of: element).map(AccessibilityElement.ID.init(rawValue:)) }
                    case (.success, nil), (.cannotComplete, _): .unanswered
                    case (let refused, _): .refused(refused)
                    }
                return (attribute, observation)
            })
        return AXAttributeBatch(
            answer: resolved.answer, slots: unique.map { attribute in AXAttributeBatch.Slot(attribute: attribute, observation: observations[attribute] ?? .refused(.attributeUnsupported)) },
            handles: handles.elements)
    }

    package static func referenced(in value: CFTypeRef) -> [AXUIElement] {
        switch CFGetTypeID(value) {
        case typeID: [unsafe unsafeDowncast(value, to: AXUIElement.self)]
        case CFArrayGetTypeID(): ((value as? [AnyObject]) ?? []).flatMap(referenced(in:))
        case CFDictionaryGetTypeID(): ((value as? [String: AnyObject]) ?? [:]).values.flatMap(referenced(in:))
        default: []
        }
    }

    package func element(at point: CGPoint) -> (answer: AXError, element: AXUIElement?) {
        written(nil) { found in unsafe AXUIElementCopyElementAtPosition(self, Float(point.x), Float(point.y), &found) }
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

    package var frame: CGRect? { attributeBatch([.position, .size]).values.frame }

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
        let values = attributeBatch([.roleDescription, .role, .title, .description, .attributedDescription]).values
        let role = values[.roleDescription]?.text.flatMap { text in text.isEmpty ? nil : text } ?? values[.role]?.text ?? NSAccessibility.Role.unknown.rawValue
        let label = [values[.title], values[.description], values[.attributedDescription]].lazy.compactMap { value in value?.text }.first { text in !text.isEmpty }
        return label.map { label in "\(role) \(String(reflecting: label))" } ?? role
    }

    private static let collectionRoles: Set<NSAccessibility.Role> = [.table, .outline, .list, .browser, .grid]
    private static let windowRoles: Set<NSAccessibility.Role> = [.window, .sheet, .drawer, .popover, .menu]
    private static let valueEditableRoles: Set<NSAccessibility.Role> = [.textField, .textArea, .comboBox, .slider, .dateField, .timeField, .dateTimeAreaRole, .incrementor, .colorWell]
    private static let contentEditableRoles: Set<NSAccessibility.Role> = [.group, .webAreaRole, .unknown]

    package func snapshot(
        requesting request: AXElementRequest = .standard, known: AXElementFacts? = nil
    ) -> (answer: AXError, element: AccessibilityElement, handles: [AXUIElement], facts: AXElementFacts?) {
        let id = AccessibilityElement.ID(rawValue: 0)
        let read = attributeBatch(request.attributes(for: known?.role))
        let values = read.values
        let role = values[.role]?.text.map(NSAccessibility.Role.init(rawValue:)) ?? known?.role
        let subrole = values[.subrole]?.text.map(NSAccessibility.Subrole.init(rawValue:))
        let performable: (answer: AXError, actions: [NSAccessibility.Action]) =
            switch (read.answer, request.includeActions, known) {
            case (.success, true, let known?): (.success, known.actions)
            case (.success, true, nil): actions()
            case (.success, false, _): (.success, [])
            case (let refused, _, _): (refused, [])
            }
        let described: [NSAccessibility.Action: String] =
            switch (request.includeActions, known) {
            case (true, let known?): known.descriptions
            case (true, nil): actionDescriptions(for: performable.actions.filter { action in action.description == action.rawValue })
            case (false, _): [:]
            }
        let checkSettable =
            role.map(Self.valueEditableRoles.contains) == true || subrole == .secureTextField || values[.editableAncestor]?.element != nil
            || (role.map(Self.contentEditableRoles.contains) == true && values[.value] != nil)
        let writable: (answer: AXError, settable: Bool)? = read.answer == .success && request.includeSettableValue && checkSettable ? isSettable(.value) : nil
        let rows: (answer: AXError, count: Int)? = read.answer == .success && request.includeRowCount && role.map(Self.collectionRoles.contains) == true ? valueCount(.rows) : nil
        let isWindowRole = role.map(Self.windowRoles.contains) == true
        let window: (answer: AXError, window: CGWindowID?) =
            switch (read.answer, request.includeWindowID, known, isWindowRole) {
            case (.success, true, let known?, _): (.success, known.window)
            case (.success, true, nil, true): drawingWindow
            default: (.success, nil)
            }
        let actionsSettled = performable.answer == .success || performable.answer.isAbsent
        let windowSettled = (request.includeWindowID || (role != nil && !isWindowRole)) && (window.answer == .success || window.answer.isAbsent)
        let settled = request.includeActions && read.answer == .success && actionsSettled && windowSettled
        let facts: AXElementFacts? = settled ? AXElementFacts(role: role, actions: performable.actions, descriptions: described, window: window.window) : nil
        return (
            read.answer,
            AccessibilityElement(
                id: id, values: values, actions: performable.actions, window: window.window, descriptions: described,
                settable: writable.flatMap { writable in writable.answer == .success ? writable.settable : nil }, rows: rows.flatMap { rows in rows.answer == .success ? rows.count : nil }),
            read.handles, facts
        )
    }
}
