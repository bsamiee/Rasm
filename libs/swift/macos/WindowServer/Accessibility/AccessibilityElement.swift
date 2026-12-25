public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency public import CoreFoundation
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import MemberwiseInit
internal import OrderedCollections

// --- [VALUES] --------------------------------------------------------------------------

package let kAXSelectTextSearchStrings = "AXSelectTextSearchStrings"
package let kAXVisibleOnlyKey = "AXVisibleOnly"

extension AXMenuItemModifiers { public static let function = Self(rawValue: 1 << 4) }

extension NSAccessibility.Attribute {
    public static let ariaCurrent = Self(rawValue: kAXARIACurrentAttribute)
    public static let ariaPosInSet = Self(rawValue: kAXARIAPosInSetAttribute)
    public static let ariaRowCount = Self(rawValue: kAXARIARowCountAttribute)
    public static let ariaSetSize = Self(rawValue: kAXARIASetSizeAttribute)
    public static let attributedDescription = Self(rawValue: "AXAttributedDescription")
    public static let chromeAXNodeId = Self(rawValue: "ChromeAXNodeId")
    public static let contentSize = Self(rawValue: "AXContentSize")
    public static let domIdentifier = Self(rawValue: kAXDOMIdentifierAttribute)
    public static let editableAncestor = Self(rawValue: kAXEditableAncestorAttribute)
    public static let enhancedUserInterface = Self(rawValue: "AXEnhancedUserInterface")
    public static let fullScreen = Self(rawValue: "AXFullScreen")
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
    public static let preferredLanguage = Self(rawValue: "AXPreferredLanguage")
    public static let sections = Self(rawValue: "AXSections")
    public static let selectedTextMarkerRange = Self(rawValue: kAXSelectedTextMarkerRangeAttribute)
    public static let supportsEventProcessedNotification = Self(rawValue: "AXSupportsEventProcessedAttribute")
    public static let supportsMainThreadIdleNotification = Self(rawValue: "AXSupportsMainThreadIdleNotification")
    public static let userInputLabels = Self(rawValue: "AXUserInputLabels")
    public static let valueIncrement = Self(rawValue: kAXValueIncrementAttribute)
    public static let valueWraps = Self(rawValue: kAXValueWrapsAttribute)
}

extension NSAccessibility.Notification {
    public static let elementBusyChanged = Self(rawValue: kAXElementBusyChangedNotification)
    public static let eventProcessed = Self(rawValue: "AXEventProcessed")
    public static let focusedTabChanged = Self(rawValue: "AXFocusedTabChanged")
    public static let layoutComplete = Self(rawValue: kAXLayoutCompleteNotification)
    public static let loadComplete = Self(rawValue: kAXLoadCompleteNotification)
    public static let mainThreadIdle = Self(rawValue: "AXMainThreadIdle")
    public static let menuClosed = Self(rawValue: kAXMenuClosedNotification)
    public static let menuItemSelected = Self(rawValue: kAXMenuItemSelectedNotification)
    public static let menuOpened = Self(rawValue: kAXMenuOpenedNotification)
    public static let remoteApplicationElementsAdded = Self(rawValue: "AXRemoteApplicationElementsAdded")
    public static let remoteApplicationElementsRemoved = Self(rawValue: "AXRemoteApplicationElementsRemoved")
}

extension NSAccessibility.NotificationUserInfoKey {
    public static let eventSourceProcessID = Self(rawValue: "AXEventSourceProcessIDKey")
    public static let eventSourceStateID = Self(rawValue: "AXEventSourceStateID")
    public static let eventSourceUserData = Self(rawValue: "AXEventSourceUserDataKey")
    public static let remoteApplicationElements = Self(rawValue: "AXRemoteApplicationElementsKey")
}

extension NSAccessibility.ParameterizedAttribute {
    public static let attributedStringForTextMarkerRange = Self(rawValue: kAXAttributedStringForTextMarkerRangeParameterizedAttribute)
    public static let indexForTextMarker = Self(rawValue: kAXIndexForTextMarkerParameterizedAttribute)
    public static let scrollToShowDescendant = Self(rawValue: "AXScrollToShowDescendant")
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
    public static let segment = Self(rawValue: "AXSegment")
}

// --- [TYPES] ---------------------------------------------------------------------------

package protocol CoreFoundationType: AnyObject { static var typeID: CFTypeID { get } }

extension CoreFoundationType { package static func decode(_ value: CFTypeRef) -> Self? { unsafe CFGetTypeID(value) == typeID ? unsafeDowncast(value, to: Self.self) : nil } }

extension NSAccessibility.Action {
    public var customName: String? {
        let lines = rawValue.split(separator: "\n", omittingEmptySubsequences: false)
        let isCustom = lines.count == 3 && zip(lines, ["Name:", "Target:", "Selector:"]).allSatisfy { line, label in line.hasPrefix(label) }
        return isCustom ? String(lines[0].dropFirst("Name:".count)) : nil
    }
}

extension AXUIElement: CoreFoundationType { package static var typeID: CFTypeID { AXUIElementGetTypeID() } }

extension AXTextMarker: CoreFoundationType { package static var typeID: CFTypeID { AXTextMarkerGetTypeID() } }

extension AXTextMarkerRange: CoreFoundationType { package static var typeID: CFTypeID { AXTextMarkerRangeGetTypeID() } }

package protocol AXValueContent { static var valueType: AXValueType { get } }

extension CGPoint: AXValueContent { package static var valueType: AXValueType { .cgPoint } }

extension CGSize: AXValueContent { package static var valueType: AXValueType { .cgSize } }

extension CGRect: AXValueContent { package static var valueType: AXValueType { .cgRect } }

extension CFRange: AXValueContent { package static var valueType: AXValueType { .cfRange } }

extension AXError: AXValueContent { package static var valueType: AXValueType { .axError } }

@MemberwiseInit(.public) public struct AXElementHandle: Hashable, Sendable { @Init(label: "_") public let element: AXUIElement }

@MemberwiseInit(.public) public struct AccessibilityElement<Reference: Hashable & Sendable>: Identifiable, Hashable, Sendable {
    public let id: Reference
    public var values: [NSAccessibility.Attribute: AttributeValue<Reference>] = [:]
    public var actions: [NSAccessibility.Action] = []
    public var window: CGWindowID? = nil
    public var descriptions: [NSAccessibility.Action: String] = [:]
    public var settable: Bool? = nil
    public var rows: Int? = nil

    public var role: NSAccessibility.Role? { values.role }

    public var subrole: NSAccessibility.Subrole? { values.subrole }

    public var frame: CGRect? { values.frame }

    public var activation: CGPoint? { values[.activationPoint]?.point }

    public var children: [Reference] { values[.children]?.elements ?? [] }

    public var sections: [(object: Reference, description: String)] {
        (values[.sections]?.list ?? []).compactMap { section in
            section.record.flatMap { fields in fields["SectionObject"]?.element.flatMap { object in fields["SectionDescription"]?.text.map { description in (object, description) } } }
        }
    }

    public var opensPopup: Bool {
        switch (role, values[.hasPopup]) {
        case (.menuBarItem, _), (.popUpButton, _), (.menuButton, _), (_, .bool(value: true)): true
        case (_, _): false
        }
    }

    public func text(_ attribute: NSAccessibility.Attribute) -> String? { values.text(attribute) }

    public func map<Other: Hashable & Sendable>(_ transform: (Reference) -> Other) -> AccessibilityElement<Other> {
        AccessibilityElement<Other>(
            id: transform(id), values: values.compactMapValues { value in value.compactMap(transform) }, actions: actions, window: window, descriptions: descriptions, settable: settable, rows: rows)
    }
}

extension AXUIElement {
    @MemberwiseInit(.public) public struct Details: OptionSet, Hashable, Sendable {
        public static let actions = Self(rawValue: 1 << 0)
        public static let settableValue = Self(rawValue: 1 << 1)
        public static let rowCount = Self(rawValue: 1 << 2)
        public static let window = Self(rawValue: 1 << 3)
        public static let all: Self = [.actions, .settableValue, .rowCount, .window]

        public let rawValue: UInt8
    }

    @MemberwiseInit(.public) public struct Request: Hashable, Sendable {
        public static let standardAttributes: [NSAccessibility.Attribute] = [
            .role, .subrole, .roleDescription, .identifier, .domIdentifier, .chromeAXNodeId, .title, .description, .attributedDescription, .embeddedImageDescriptionAttribute, .filename, .help,
            .userInputLabels, .url, .position, .size, .activationPoint, .parent, .children, .childrenInNavigationOrderAttribute, .window, .topLevelUIElement, .titleUIElement, .linkedUIElements,
            .sections, .tabs, .value, .containsProtectedContent, .enabled, .focused, .selected, .expanded, .disclosing, .alternateUIVisible, .edited, .required, .invalid, .ariaCurrent, .hasPopup,
            .popupValue, .editableAncestor, .minValue, .maxValue, .valueIncrement, .valueWraps, .valueDescription, .orientation, .allowedValues, .sortDirection, .document, .modal, .fullScreen,
            .minimized, .loaded, .loadingProgress, .defaultButton, .cancelButton, .closeButton, .minimizeButton, .zoomButton, .fullScreenButton, .columns, .visibleColumns, .visibleRows,
            .visibleChildren, .header, .columnIndexRange, .disclosedByRow, .disclosureLevel, .index, .ariaPosInSet, .contentSize, .horizontalScrollBar, .verticalScrollBar, .placeholderValue,
            .selectedText, .selectedTextRange, .selectedTextRanges, .textInputMarkedRangeAttribute, .visibleCharacterRange, .numberOfCharacters, .insertionPointLineNumber, .menuItemCmdChar,
            .menuItemCmdGlyph, .menuItemCmdModifiers, .menuItemCmdVirtualKey, .menuItemMarkChar, .menuItemPrimaryUIElement, .headingLevelAttribute, .languageAttribute, .visitedAttribute,
            .blockQuoteLevelAttribute
        ]

        private static let actionOnlyAttributes: Set<NSAccessibility.Attribute> = [
            .chromeAXNodeId, .activationPoint, .editableAncestor, .allowedValues, .selectedText, .headingLevelAttribute, .languageAttribute, .visitedAttribute, .blockQuoteLevelAttribute
        ]

        private static let treeAttributes: [NSAccessibility.Attribute] = standardAttributes.filter { attribute in !actionOnlyAttributes.contains(attribute) }

        private static let nonLeafAttributes: Set<NSAccessibility.Attribute> = [
            .childrenInNavigationOrderAttribute, .window, .topLevelUIElement, .document, .fullScreen, .minimized, .loaded, .loadingProgress, .defaultButton, .cancelButton, .closeButton,
            .minimizeButton, .zoomButton, .fullScreenButton, .visibleColumns, .visibleRows, .visibleChildren, .menuItemCmdChar, .menuItemCmdGlyph, .menuItemCmdModifiers, .menuItemCmdVirtualKey,
            .menuItemMarkChar, .menuItemPrimaryUIElement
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
            ([.loaded, .loadingProgress], [.webAreaRole, .group, .unknown]), ([.headingLevelAttribute], [.headingRole, .unknown]), ([.visitedAttribute], [.link, .unknown]),
            ([.embeddedImageDescriptionAttribute], [.image, .unknown]),
            ([.menuItemCmdChar, .menuItemCmdGlyph, .menuItemCmdModifiers, .menuItemCmdVirtualKey, .menuItemMarkChar, .menuItemPrimaryUIElement], [.menuItem, .menuBarItem, .unknown]),
            ([.contentSize, .horizontalScrollBar, .verticalScrollBar], [.scrollArea, .unknown]), ([.tabs], [.tabGroup, .unknown]),
            ([.columns, .visibleColumns, .visibleRows, .visibleChildren, .sortDirection], [.table, .outline, .list, .browser, .grid, .column, .button, .cell, .group, .unknown]),
            ([.header, .columnIndexRange, .disclosedByRow, .disclosureLevel, .index], [.table, .outline, .list, .browser, .grid, .column, .row, .cell, .disclosureTriangle, .group, .unknown]),
            (
                [.placeholderValue, .selectedText, .selectedTextRange, .selectedTextRanges, .textInputMarkedRangeAttribute, .visibleCharacterRange, .numberOfCharacters, .insertionPointLineNumber],
                [.textField, .textArea, .comboBox, .dateField, .timeField, .dateTimeAreaRole, .staticText, .webAreaRole, .group, .unknown]
            ),
            (
                [.minValue, .maxValue, .valueIncrement, .valueWraps, .valueDescription, .orientation],
                [
                    .slider, .incrementor, .valueIndicator, .levelIndicator, .progressIndicator, .busyIndicator, .relevanceIndicator, .splitter, .scrollBar, .textField, .comboBox, .button, .group,
                    .unknown
                ]
            ), ([.windows, .menuBar, .extrasMenuBar, .focusedUIElement, .focusedWindow, .frontmost, .hidden], [.application])
        ]

        public static let standard = Self()
        public static let tree = Self(attributes: treeAttributes, details: [.actions, .rowCount, .window])
        public static let leaf = Self(attributes: leafAttributes, details: [.actions, .rowCount])
        public static let application = Self(attributes: applicationAttributes, details: [])
        public static let windowHeader = Self(attributes: windowHeaderAttributes, details: .window)
        public static let menu = Self(attributes: menuAttributes, details: [.actions, .window])

        public var attributes: [NSAccessibility.Attribute] = Self.standardAttributes
        public var details: Details = Details.all

        private static let rolesByAttribute: [NSAccessibility.Attribute: Set<NSAccessibility.Role>] = Dictionary(
            roleScopedAttributes.flatMap { rule in rule.attributes.map { attribute in (attribute, rule.roles) } }
        ) { first, _ in first }

        func attributes(for role: NSAccessibility.Role?) -> [NSAccessibility.Attribute] {
            role.map { role in attributes.filter { attribute in Self.rolesByAttribute[attribute]?.contains(role) ?? true } } ?? attributes
        }
    }

    public enum Observation: Hashable, Sendable {
        case value(AttributeValue<AXElementHandle>)
        case refused(AXError)
        case unanswered
        case malformed

        var isUnanswered: Bool {
            switch self {
            case .refused(.cannotComplete), .unanswered: true
            case .value, .refused, .malformed: false
            }
        }

        var projected: AttributeValue<AXElementHandle>? {
            switch self {
            case .value(let value): value
            case .refused(let answer) where answer.isAbsent: nil
            case .unanswered, .malformed: nil
            case .refused(let answer): .refused(error: .known(answer))
            }
        }
    }

    public struct Attributes: Sendable {
        public let answer: AXError
        public let observations: [NSAccessibility.Attribute: Observation]
        public let values: [NSAccessibility.Attribute: AttributeValue<AXElementHandle>]
        private let process: pid_t?

        init(answer: AXError, observations: [NSAccessibility.Attribute: Observation], process: pid_t?) {
            (self.answer, self.observations, self.process) = (answer, observations, process)
            values = observations.compactMapValues(\.projected)
        }

        public func answered() throws(WindowServerError) -> Self { try answer.answered(self, process: process) ?? self }

        public func value(_ attribute: NSAccessibility.Attribute) throws(WindowServerError) -> AttributeValue<AXElementHandle>? {
            switch observations[attribute] {
            case .value(let value)?: value
            case .refused(let refusal)?: try refusal.answered(nil, process: process)
            case .unanswered?: throw WindowServerError.unanswered
            case .malformed?, nil: nil
            }
        }

        public func isProtected() throws(WindowServerError) -> Bool {
            let (subrole, isMarked) = try (value(.subrole)?.text, value(.containsProtectedContent)?.bool)
            return subrole == NSAccessibility.Subrole.secureTextField.rawValue || isMarked == true
        }

        public func elements(_ attribute: NSAccessibility.Attribute) -> [AXUIElement] { (values[attribute]?.elements ?? []).map(\.element) }
    }

    public struct Projection<Value>: Sendable {
        let read: @Sendable (AXUIElement) throws(WindowServerError) -> Value?

        public init(_ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: @escaping @Sendable () -> CFTypeRef?, decoding decode: @escaping @Sendable (CFTypeRef) -> Value?) {
            read = { element throws(WindowServerError) in
                switch parameter() {
                case let encoded?: try element.value(attribute, passing: encoded).flatMap(decode)
                case nil: throw WindowServerError(.illegalArgument, process: element.process)
                }
            }
        }

        private init(_ attribute: NSAccessibility.ParameterizedAttribute, at index: Int, decoding decode: @escaping @Sendable (AttributeValue<AXElementHandle>) -> Value?) {
            self.init(attribute, passing: { (0..<NSNotFound).contains(index) ? index as NSNumber : nil }, decoding: { raw in AttributeValue.decode(raw).flatMap(decode) })
        }

        private init(_ attribute: NSAccessibility.ParameterizedAttribute, over range: Range<Int>, decoding decode: @escaping @Sendable (CFTypeRef) -> Value?) {
            self.init(
                attribute, passing: { range.lowerBound >= 0 && range.upperBound != NSNotFound ? AXValue.encode(CFRange(location: range.lowerBound, length: range.count)) : nil }, decoding: decode)
        }

        public static func line(containing index: Int) -> Self where Value == Int { Self(.lineForIndex, at: index, decoding: \.index) }

        public static func range(ofLine line: Int) -> Self where Value == Range<Int> {
            Self(.rangeForLine, at: line) { value in value.range.map { range in range.location..<(range.location + range.length) } }
        }

        public static func bounds(of range: Range<Int>) -> Self where Value == CGRect { Self(.boundsForRange, over: range) { raw in AttributeValue.decode(raw)?.rect } }

        public static func string(in range: Range<Int>) -> Self where Value == String { Self(.stringForRange, over: range) { raw in raw as? String } }

        public static func attributedString(in range: Range<Int>) -> Self where Value == NSAttributedString { Self(.attributedStringForRange, over: range) { raw in raw as? NSAttributedString } }

        public static func cell(column: Int, row: Int) -> Self where Value == AXUIElement {
            Self(.cellForColumnAndRow, passing: { [column, row].allSatisfy((0..<NSNotFound).contains) ? [column as NSNumber, row as NSNumber] as CFArray : nil }, decoding: AXUIElement.decode)
        }
    }

    public struct Read: Sendable {
        public let element: AccessibilityElement<AXElementHandle>
        public let attributes: Attributes
    }

    struct Facts: Equatable, Sendable {
        let role: NSAccessibility.Role?
        let actions: [NSAccessibility.Action]
        let descriptions: [NSAccessibility.Action: String]
        let window: CGWindowID?
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXError {
    public var isAbsent: Bool {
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

    package func check(process: pid_t?, call: AccessibilityCall = .read) throws(WindowServerError) {
        switch self {
        case .success: ()
        case let refused: throw WindowServerError(refused, process: process, call: call)
        }
    }
}

extension Result where Failure == WindowServerError {
    public func available<Thrown: Error>(as convert: (WindowServerError) -> Thrown = { (error: WindowServerError) in error }) throws(Thrown) -> Success? {
        switch self {
        case .success(let value): value
        case .failure(let error) where error == .notOpen || error.isAbsent: nil
        case .failure(let error): throw convert(error)
        }
    }
}

func written<Value, Status>(_ initial: Value, by call: (inout Value) -> Status) -> (Status, Value) {
    var value = initial
    let status = call(&value)
    return (status, value)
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

extension Dictionary where Key == NSAccessibility.Attribute, Value: AttributeProjecting {
    public var role: NSAccessibility.Role? { text(.role).map(NSAccessibility.Role.init(rawValue:)) }

    public var subrole: NSAccessibility.Subrole? { text(.subrole).map(NSAccessibility.Subrole.init(rawValue:)) }

    public var frame: CGRect? { self[.position]?.geometry.point.flatMap { origin in self[.size]?.geometry.size.map { size in CGRect(origin: origin, size: size) } } }

    public func text(_ attribute: NSAccessibility.Attribute) -> String? { self[attribute]?.string.flatMap { text in text.isEmpty ? nil : text } }
}

extension AXUIElement {

    // --- [IDENTITY]

    public var process: pid_t? { Self.succeeded(written(pid_t.zero) { pid in unsafe AXUIElementGetPid(self, &pid) }).flatMap { pid in pid > 0 ? pid : nil } }

    public var actualProcess: pid_t? { if #_hasSymbol(unsafe _AXUIElementGetActualPid) { Self.succeeded(written(pid_t.zero) { pid in unsafe _AXUIElementGetActualPid(self, &pid) }) } else { nil } }

    public var drawingWindowID: CGWindowID? { drawingWindow.window }

    static func remote(_ number: UInt64, of pid: pid_t) -> AXUIElement? {
        let owner: [UInt8] = [pid, 0, 0x636F_636F].flatMap { (field: Int32) -> [UInt8] in unsafe withUnsafeBytes(of: field, Array.init) }
        let element: [UInt8] = unsafe withUnsafeBytes(of: number, Array.init)
        return if #_hasSymbol(_AXUIElementCreateWithRemoteToken) { _AXUIElementCreateWithRemoteToken(Data(owner + element) as CFData) } else { nil }
    }

    var drawingWindow: (answer: AXError, window: CGWindowID?) {
        let (answer, window): (AXError, CGWindowID) =
            if #_hasSymbol(unsafe _AXUIElementGetWindow) { written(kCGNullWindowID) { window in unsafe _AXUIElementGetWindow(self, &window) } } else { (.notImplemented, kCGNullWindowID) }
        return (answer, Self.succeeded((answer, window)).flatMap { window in window == kCGNullWindowID ? nil : window })
    }

    private static func succeeded<Value>(_ read: (AXError, Value)) -> Value? { read.0 == .success ? read.1 : nil }

    // --- [ATTRIBUTES]

    public var role: NSAccessibility.Role? { (try? value(.role))?.text.map(NSAccessibility.Role.init(rawValue:)) }

    public var frame: CGRect? { attributes([.position, .size]).values.frame }

    public func rawAttribute(_ attribute: NSAccessibility.Attribute) throws(WindowServerError) -> CFTypeRef? {
        let (answer, value) = written(CFTypeRef?.none) { value in unsafe AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value) }
        return try answer.answered(value, process: process)
    }

    public func value(_ attribute: NSAccessibility.Attribute) throws(WindowServerError) -> AttributeValue<AXElementHandle>? {
        try rawAttribute(attribute).flatMap { raw in AttributeValue.decode(raw) }
    }

    public func elements(_ attribute: NSAccessibility.Attribute, in range: Range<Int>? = nil) throws(WindowServerError) -> [AXUIElement] {
        switch range {
        case nil: return try rawAttribute(attribute).map(Self.referenced(in:)) ?? []
        case let range?:
            let requested = range.clamped(to: 0..<Int.max)
            let first = slice(attribute, requested)
            let read = try first.answer == .illegalArgument ? slice(attribute, requested.clamped(to: 0..<(count(of: attribute) ?? 0))) : first
            return try read.answer.answered(read.elements, process: process) ?? []
        }
    }

    public func elements(_ attribute: NSAccessibility.Attribute, limit: Int) throws(WindowServerError) -> (elements: [AXUIElement], truncated: Bool) {
        switch limit {
        case ...0: return ([], (try count(of: attribute) ?? 0) > 0)
        default:
            let page = try elements(attribute, in: 0..<(limit == .max ? limit : limit + 1))
            return (Array(page.prefix(limit)), page.count > limit)
        }
    }

    public func windows() throws(WindowServerError) -> [AXUIElement] {
        let sources: [NSAccessibility.Attribute] = [.windows, .focusedWindow, .mainWindow]
        let read = attributes(sources)
        _ = try read.value(.windows)
        return OrderedSet(sources.flatMap(read.elements)).elements
    }

    private func slice(_ attribute: NSAccessibility.Attribute, _ range: Range<Int>) -> (answer: AXError, elements: [AXUIElement]) {
        let (answer, values): (AXError, CFArray?) =
            range.isEmpty ? (.success, nil) : written(nil) { values in unsafe AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, range.lowerBound, range.count, &values) }
        return (answer, values.map(Self.referenced(in:)) ?? [])
    }

    public func count(of attribute: NSAccessibility.Attribute) throws(WindowServerError) -> Int? {
        let (answer, count) = written(0) { count in unsafe AXUIElementGetAttributeValueCount(self, attribute.rawValue as CFString, &count) }
        return try answer.answered(count, process: process)
    }

    public func attributes(_ requested: [NSAccessibility.Attribute]) -> Attributes {
        let copy = { (names: [NSAccessibility.Attribute]) -> (answer: AXError, values: [AnyObject]) in
            let (answer, values): (AXError, CFArray?) =
                names.isEmpty ? (.success, nil) : written(nil) { values in unsafe AXUIElementCopyMultipleAttributeValues(self, names.map(\.rawValue) as CFArray, [], &values) }
            return (answer, answer == .success ? (values as? [AnyObject]) ?? [] : [])
        }
        let initial = copy(requested)
        let advertised: [NSAccessibility.Attribute]? =
            switch initial.answer {
            case .failure, .attributeUnsupported, .illegalArgument: Self.succeeded(names { list in unsafe AXUIElementCopyAttributeNames(self, &list) })
            default: nil
            }
        let offered = advertised.map { names in requested.filter(Set(names).contains) }
        let read = offered.map(copy) ?? initial
        let observed = (offered ?? requested).enumerated().map { index, name -> (NSAccessibility.Attribute, Observation) in
            let observation: Observation =
                switch (read.answer, read.values.indices.contains(index) ? read.values[index] : nil) {
                case (.success, let raw?): AttributeValue.observe(raw)
                case (.success, nil), (.cannotComplete, _): .unanswered
                case (let refused, _): .refused(refused)
                }
            return (name, observation)
        }
        let unsupported = offered.map { _ in requested.map { name in (name, Observation.refused(.attributeUnsupported)) } } ?? []
        return Attributes(answer: read.answer, observations: Dictionary(observed + unsupported) { observed, _ in observed }, process: process)
    }

    package static func referenced(in value: CFTypeRef) -> [AXUIElement] {
        switch CFGetTypeID(value) {
        case typeID: [unsafe unsafeDowncast(value, to: AXUIElement.self)]
        case CFArrayGetTypeID(): ((value as? [AnyObject]) ?? []).flatMap(referenced(in:))
        case CFDictionaryGetTypeID(): ((value as? [String: AnyObject]) ?? [:]).values.flatMap(referenced(in:))
        default: []
        }
    }

    private func names<Name: RawRepresentable<String>>(by copy: (inout CFArray?) -> AXError) -> (AXError, [Name]) {
        let (answer, list) = written(nil, by: copy)
        return (answer, ((list as? [String]) ?? []).compactMap(Name.init(rawValue:)))
    }

    private func offered<Name: RawRepresentable<String>>(by copy: (inout CFArray?) -> AXError) throws(WindowServerError) -> [Name] {
        let (answer, names): (AXError, [Name]) = names(by: copy)
        return try answer.answered(names, process: process) ?? []
    }

    public func attributeNames() throws(WindowServerError) -> [NSAccessibility.Attribute] { try offered { list in unsafe AXUIElementCopyAttributeNames(self, &list) } }

    public func isSettable(_ attribute: NSAccessibility.Attribute) throws(WindowServerError) -> Bool {
        let (answer, settable) = written(DarwinBoolean(false)) { settable in unsafe AXUIElementIsAttributeSettable(self, attribute.rawValue as CFString, &settable) }
        return try answer.answered(settable.boolValue, process: process) ?? false
    }

    public func set(_ attribute: NSAccessibility.Attribute, to value: AttributeValue<AXElementHandle>) throws(WindowServerError) {
        try (value.accessibility.map { encoded in writeAttribute(attribute, value: encoded) } ?? .illegalArgument).check(process: process, call: .action)
    }

    package func writeAttribute(_ attribute: NSAccessibility.Attribute, value: CFTypeRef) -> AXError { AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, value) }

    // --- [PARAMETERIZED_ATTRIBUTES]

    public func parameterizedAttributes() throws(WindowServerError) -> Set<NSAccessibility.ParameterizedAttribute> {
        Set(try offered { list in unsafe AXUIElementCopyParameterizedAttributeNames(self, &list) })
    }

    package func answer(to attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef) -> (answer: AXError, value: CFTypeRef?) {
        written(nil) { value in unsafe AXUIElementCopyParameterizedAttributeValue(self, attribute.rawValue as CFString, parameter, &value) }
    }

    public func value(_ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef) throws(WindowServerError) -> CFTypeRef? {
        let (answer, value) = answer(to: attribute, passing: parameter)
        return try answer.answered(value, process: process)
    }

    public func value<Value>(_ projection: Projection<Value>) throws(WindowServerError) -> Value? { try projection.read(self) }

    // --- [ACTIONS]

    public func actions() throws(WindowServerError) -> [NSAccessibility.Action] { try offered { list in unsafe AXUIElementCopyActionNames(self, &list) } }

    public func actionDescriptions(for actions: [NSAccessibility.Action]) -> [NSAccessibility.Action: String] {
        Dictionary(actions.compactMap { (action: NSAccessibility.Action) -> (NSAccessibility.Action, String)? in (action.customName ?? describedAction(action)).map { text in (action, text) } }) {
            first, _ in first
        }
    }

    private func describedAction(_ action: NSAccessibility.Action) -> String? {
        let (answer, text) = written(CFString?.none) { text in unsafe AXUIElementCopyActionDescription(self, action.rawValue as CFString, &text) }
        return answer == .success ? text.map { text in text as String } : nil
    }

    public func perform(_ action: NSAccessibility.Action) throws(WindowServerError) { try performAction(action).check(process: process, call: .action) }

    package func performAction(_ action: NSAccessibility.Action) -> AXError { AXUIElementPerformAction(self, action.rawValue as CFString) }

    // --- [HIERARCHY]

    private static let maxAncestorDepth = 256

    package var parentChain: some Sequence<Result<AXUIElement, WindowServerError>> {
        sequence(first: (link: Result<AXUIElement, WindowServerError>.success(self), seen: Set([self]))) { prior in
            let read = prior.link.flatMap { element in Result { () throws(WindowServerError) in try element.elements(.parent).first } }
            return switch (prior.link, read) {
            case (.success, .success(let parent?)) where !prior.seen.contains(parent): (.success(parent), prior.seen.union([parent]))
            case (.success, .failure(let refused)): (.failure(refused), prior.seen)
            case (.success, .success), (.failure, _): nil
            }
        }.prefix(Self.maxAncestorDepth + 1).lazy.map(\.link)
    }

    package func ancestry(reading attributes: [NSAccessibility.Attribute]) -> some Sequence<Result<(element: AXUIElement, read: Attributes), WindowServerError>> {
        sequence(state: (next: Result<AXUIElement, WindowServerError>?.some(.success(self)), seen: Set<AXUIElement>())) {
            climb -> Result<(element: AXUIElement, read: Attributes), WindowServerError>? in
            switch climb.next {
            case .success(let element)? where climb.seen.insert(element).inserted:
                let read = Result { () throws(WindowServerError) in try element.attributes(attributes + [.parent]).answered() }
                let parent = read.flatMap { read in Result { () throws(WindowServerError) in try read.value(.parent) }.map { _ in read.elements(.parent).first } }
                climb.next =
                    switch (read, parent) {
                    case (.failure, _), (_, .success(nil)): nil
                    case (.success, .success(let above?)): .success(above)
                    case (.success, .failure(let refused)): .failure(refused)
                    }
                return read.map { read in (element: element, read: read) }
            case .failure(let refused)?:
                climb.next = nil
                return .failure(refused)
            case .success?, nil: return nil
            }
        }.prefix(Self.maxAncestorDepth + 1)
    }

    public var ancestors: some Sequence<AXUIElement> { parentChain.lazy.compactMap { link in link[case: \.success] } }

    public func element(at point: CGPoint) throws(WindowServerError) -> AXUIElement? {
        let (answer, element) = written(AXUIElement?.none) { found in unsafe AXUIElementCopyElementAtPosition(self, Float(point.x), Float(point.y), &found) }
        return try answer.answered(element, process: process)
    }

    // --- [SNAPSHOTS]

    public var diagnosticName: String {
        let values = attributes([.roleDescription, .role, .title, .description, .attributedDescription]).values
        let role = values.text(.roleDescription) ?? values.text(.role) ?? NSAccessibility.Role.unknown.rawValue
        let label = [NSAccessibility.Attribute.title, .description, .attributedDescription].lazy.compactMap(values.text).first
        return label.map { label in "\(role) \(String(reflecting: label))" } ?? role
    }

    private static let collectionRoles: Set<NSAccessibility.Role> = [.table, .outline, .list, .browser, .grid]
    private static let windowRoles: Set<NSAccessibility.Role> = [.window, .sheet, .drawer, .popover, .menu]
    private static let valueEditableRoles: Set<NSAccessibility.Role> = [.textField, .textArea, .comboBox, .slider, .dateField, .timeField, .dateTimeAreaRole, .incrementor, .colorWell]
    private static let contentEditableRoles: Set<NSAccessibility.Role> = [.group, .webAreaRole, .unknown]

    public func snapshot(requesting request: Request = .standard) -> Read { snapshot(requesting: request, known: nil).read }

    func snapshot(requesting request: Request, known: Facts?) -> (read: Read, facts: Facts?) {
        let attributes = attributes(request.attributes(for: known?.role))
        let values = attributes.values
        let role = values.role ?? known?.role
        let isAsked = { (detail: Details) in attributes.answer == .success && request.details.contains(detail) }
        let isWindow = role.map(Self.windowRoles.contains) == true
        let isEditable =
            role.map(Self.valueEditableRoles.contains) == true || values.subrole == .secureTextField || values[.editableAncestor]?.element != nil
            || (role.map(Self.contentEditableRoles.contains) == true && values[.value] != nil)
        let (offered, actions): (AXError, [NSAccessibility.Action]) =
            switch (isAsked(.actions), known) {
            case (true, let known?): (.success, known.actions)
            case (true, nil): names { list in unsafe AXUIElementCopyActionNames(self, &list) }
            case (false, _): (attributes.answer, [])
            }
        let (drawn, window): (AXError, CGWindowID?) =
            switch (isAsked(.window), known) {
            case (true, let known?): (.success, known.window)
            case (true, nil) where isWindow: drawingWindow
            case (true, nil), (false, _): (.success, nil)
            }
        let undescribed: [NSAccessibility.Action] = actions.filter { action in action.description == action.rawValue }
        let descriptions = isAsked(.actions) ? known?.descriptions ?? actionDescriptions(for: undescribed) : [:]
        let settable: Bool? = isAsked(.settableValue) && isEditable ? try? isSettable(.value) : nil
        let isCollection = role.map(Self.collectionRoles.contains) == true
        let rows: Int? = isAsked(.rowCount) && isCollection ? try? count(of: .rows) : nil
        let element = AccessibilityElement(id: AXElementHandle(self), values: values, actions: actions, window: window, descriptions: descriptions, settable: settable, rows: rows)
        let placed = request.details.contains(.window) || (role != nil && !isWindow)
        let answers: [AXError] = [offered, drawn]
        let isAnswered = answers.allSatisfy { answer in answer == .success || answer.isAbsent }
        let isSettled = isAsked(.actions) && placed && isAnswered
        return (Read(element: element, attributes: attributes), isSettled ? Facts(role: role, actions: actions, descriptions: element.descriptions, window: window) : nil)
    }
}
