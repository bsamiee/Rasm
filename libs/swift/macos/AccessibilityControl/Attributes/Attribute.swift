public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
public import CasePathsCore
public import Foundation
internal import MacOSSPI
internal import Processes

// --- [TYPES] ---------------------------------------------------------------------------

public struct ReadOnly: Sendable {}

public struct ReadWrite<Value: Sendable>: Sendable { fileprivate let encode: @Sendable (Value) -> AttributeValue<Element> }

public struct Attribute<Value: Sendable, Access: Sendable>: Sendable {
    public struct Binding: Sendable {
        public let attribute: Attribute
        public let element: Element

        // --- [READS_AND_WRITES]

        public func callAsFunction(
            priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> Value {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
                try attribute.value(raw.observation(of: attribute.name).requiredValue(process: element.process?.pid), in: element.client)
            }
        }

        public func isSettable(priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> Bool {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.isSettable(attribute.name) }
        }

        public func callAsFunction(
            assign value: Value, priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) where Access == ReadWrite<Value> { try await element.set(attribute, to: value, priority: priority, timeout: timeout, file: file, line: line) }

        // --- [COLLECTIONS]

        public func count(priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> Int {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.attributeCount(attribute.name) }
        }

        public func callAsFunction(
            range: Range<Int>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> Value {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
                let page = try raw.attributeValues(attribute.name, in: range).required(or: .absent)
                return try attribute.value(page, in: element.client)
            }
        }

        public subscript<Item: Sendable>(_ index: Int, file: StaticString = #fileID, line: UInt = #line) -> Item where Value == [Item] {
            get async throws(AccessibilityError) {
                switch index {
                case 0..<NSNotFound:
                    let values = try await self(range: index..<(index + 1), file: file, line: line)
                    return try values.first.required(or: .absent.located(file: file, line: line))
                default: throw AccessibilityError.invalidValue(.number(Double(index))).located(file: file, line: line)
                }
            }
        }
    }

    public let name: NSAccessibility.Attribute
    private let decode: @Sendable (AttributeValue<Element>) -> Value?
    fileprivate let access: Access

    public init(_ name: NSAccessibility.Attribute, decoding decode: @escaping @Sendable (AttributeValue<Element>) -> Value?) where Access == ReadOnly {
        (self.name, self.decode, access) = (name, decode, ReadOnly())
    }

    public init(_ name: NSAccessibility.Attribute, decoding decode: @escaping @Sendable (AttributeValue<Element>) -> Value?, encoding encode: @escaping @Sendable (Value) -> AttributeValue<Element>)
    where Access == ReadWrite<Value> { (self.name, self.decode, access) = (name, decode, ReadWrite(encode: encode)) }

    public init<Item: Sendable>(_ name: NSAccessibility.Attribute, elements decode: @escaping @Sendable (AttributeValue<Element>) -> Item?) where Value == [Item], Access == ReadOnly {
        self.init(name, decoding: Self.collectionDecoder(decode))
    }

    public init<Item: Sendable>(
        _ name: NSAccessibility.Attribute, elements decode: @escaping @Sendable (AttributeValue<Element>) -> Item?, encoding encode: @escaping @Sendable (Item) -> AttributeValue<Element>
    ) where Value == [Item], Access == ReadWrite<Value> { self.init(name, decoding: Self.collectionDecoder(decode), encoding: { .list(values: $0.map(encode)) }) }

    public init(_ name: NSAccessibility.Attribute) where Value == AttributeValue<Element>, Access == ReadWrite<Value> { self.init(name, decoding: { $0 }, encoding: { $0 }) }

    public init(_ name: NSAccessibility.Attribute, case path: CaseKeyPath<AttributeValue<Element>, Value>) where Access == ReadWrite<Value> {
        let match = AnyCasePath(path)
        self.init(name, decoding: { match.extract(from: $0) }, encoding: { match.embed($0) })
    }

    public init(_ name: NSAccessibility.Attribute) where Value: RawRepresentable<String>, Access == ReadOnly { self.init(name) { $0.text.flatMap(Value.init(rawValue:)) } }

    fileprivate init(_ name: NSAccessibility.Attribute) where Value == [Element], Access == ReadOnly { self.init(name, elements: \.element) }

    fileprivate init(_ name: NSAccessibility.Attribute) where Value == [Element], Access == ReadWrite<Value> { self.init(name, elements: \.element, encoding: AttributeValue.element(id:)) }

    fileprivate init(_ name: NSAccessibility.Attribute) where Value == Element, Access == ReadOnly { self.init(name, decoding: \.element) }

    fileprivate init(_ name: NSAccessibility.Attribute) where Value == Element, Access == ReadWrite<Value> { self.init(name, case: \.element) }

    fileprivate init(_ name: NSAccessibility.Attribute) where Value == Bool, Access == ReadOnly { self.init(name, decoding: \.flag) }

    fileprivate init(_ name: NSAccessibility.Attribute) where Value == Bool, Access == ReadWrite<Value> { self.init(name, decoding: \.flag, encoding: AttributeValue.bool(value:)) }

    private static func collectionDecoder<Item: Sendable>(_ decode: @escaping @Sendable (AttributeValue<Element>) -> Item?) -> @Sendable (AttributeValue<Element>) -> [Item]? {
        { value in
            value.list.flatMap { values in
                let items = values.compactMap(decode)
                return switch items.count {
                case values.count: items
                default: nil
                }
            }
        }
    }

    func value(_ value: AttributeValue<AXElementHandle>, in client: AccessibilityClient) throws(AccessibilityError) -> Value { try decode(client.bind(value)).required() }

    fileprivate func decoded(_ reply: Result<AttributeValue<Element>, AccessibilityError>?, file: StaticString, line: UInt) -> Result<Value, AccessibilityError> {
        (reply ?? .failure(.missing.located(file: file, line: line))).flatMap { value in decode(value).map(Result.success) ?? .failure(.malformed.located(file: file, line: line)) }
    }
}

extension Element {
    public struct Names: Sendable {
        public static let scalarRelationships: Set<NSAccessibility.Attribute> = {
            func scalar<Access>(_ key: KeyPath<Self, Attribute<Element, Access>>) -> NSAccessibility.Attribute { Element.names[keyPath: key].name }
            return [
                scalar(\.parent), scalar(\.titleUIElement), scalar(\.topLevelUIElement), scalar(\.focusedApplication), scalar(\.focusedUIElement), scalar(\.focusedWindow), scalar(\.mainWindow),
                scalar(\.window), scalar(\.cancelButton), scalar(\.clearButton), scalar(\.closeButton), scalar(\.decrementButton), scalar(\.defaultButton), scalar(\.fullScreenButton),
                scalar(\.growArea), scalar(\.horizontalScrollBar), scalar(\.incrementButton), scalar(\.incrementor), scalar(\.minimizeButton), scalar(\.overflowButton), scalar(\.proxy),
                scalar(\.searchButton), scalar(\.searchMenu), scalar(\.toolbarButton), scalar(\.verticalScrollBar), scalar(\.zoomButton), scalar(\.ampmField), scalar(\.dayField), scalar(\.hourField),
                scalar(\.minuteField), scalar(\.monthField), scalar(\.secondField), scalar(\.yearField), scalar(\.extrasMenuBar), scalar(\.menuBar), scalar(\.menuItemPrimaryUIElement),
                scalar(\.shownMenu), scalar(\.disclosedByRow), scalar(\.header), scalar(\.activeElement), scalar(\.editableAncestor), scalar(\.focusableAncestor), scalar(\.highestEditableAncestor),
                scalar(\.mathBase), scalar(\.mathFractionDenominator), scalar(\.mathFractionNumerator), scalar(\.mathOver), scalar(\.mathRootIndex), scalar(\.mathRootRadicand),
                scalar(\.mathSubscript), scalar(\.mathSuperscript), scalar(\.mathUnder)
            ]
        }()

        public static let arrayAttributes: Set<NSAccessibility.Attribute> = {
            func array<Item, Access>(_ key: KeyPath<Self, Attribute<[Item], Access>>) -> NSAccessibility.Attribute { Element.names[keyPath: key].name }
            return [
                array(\.allowedValues), array(\.selectedTextRanges), array(\.sharedTextUIElements), array(\.children), array(\.childrenInNavigationOrder), array(\.contents), array(\.labelUIElements),
                array(\.linkedUIElements), array(\.nextContents), array(\.previousContents), array(\.sections), array(\.selectedChildren), array(\.servesAsTitleForUIElements),
                array(\.visibleChildren), array(\.sharedFocusElements), array(\.windows), array(\.handles), array(\.splitters), array(\.tabs), array(\.markerUIElements),
                array(\.columnHeaderUIElements), array(\.columns), array(\.columnTitles), array(\.disclosedRows), array(\.rowHeaderUIElements), array(\.rows), array(\.selectedCells),
                array(\.selectedColumns), array(\.selectedRows), array(\.visibleCells), array(\.visibleColumns), array(\.visibleRows), array(\.describedBy), array(\.domClassList),
                array(\.dropEffects), array(\.errorMessageElements), array(\.linkUIElements), array(\.owns), array(\.mathPostscripts), array(\.mathPrescripts), .userInputLabels
            ]
        }()

        public init() {}

        // --- [IDENTITY]

        public var attributedDescription: Attribute<AttributedText<Element>, ReadOnly> { .init(.attributedDescription, decoding: \.attributedText) }
        public var className: Attribute<String, ReadOnly> { .init(.init(rawValue: "AXClassName"), decoding: \.text) }
        public var document: Attribute<URL, ReadOnly> { .init(.document) { $0.url ?? $0.text.flatMap(URL.init(string:)) } }
        public var embeddedImageDescription: Attribute<String, ReadOnly> { .init(.embeddedImageDescriptionAttribute, decoding: \.text) }
        public var filename: Attribute<String, ReadOnly> { .init(.filename, decoding: \.text) }
        public var help: Attribute<String, ReadOnly> { .init(.help, decoding: \.text) }
        public var identifier: Attribute<String, ReadOnly> { .init(.identifier, decoding: \.text) }
        public var language: Attribute<String, ReadOnly> { .init(.languageAttribute, decoding: \.text) }
        public var localizedDescription: Attribute<String, ReadOnly> { .init(.description, decoding: \.text) }
        public var orientation: Attribute<NSAccessibility.OrientationValue, ReadOnly> { .init(.orientation) }
        public var placeholderValue: Attribute<String, ReadOnly> { .init(.placeholderValue, decoding: \.text) }
        public var preferredLanguage: Attribute<String, ReadOnly> { .init(.preferredLanguage, decoding: \.text) }
        public var role: Attribute<NSAccessibility.Role, ReadOnly> { .init(.role) }
        public var roleDescription: Attribute<String, ReadOnly> { .init(.roleDescription, decoding: \.text) }
        public var sortDirection: Attribute<NSAccessibility.SortDirectionValue, ReadOnly> { .init(.sortDirection) }
        public var subrole: Attribute<NSAccessibility.Subrole, ReadOnly> { .init(.subrole) }
        public var title: Attribute<String, ReadOnly> { .init(.title, decoding: \.text) }
        public var url: Attribute<URL, ReadOnly> { .init(.url, decoding: \.url) }

        // --- [VALUES]

        public var allowedValues: Attribute<[AttributeValue<Element>], ReadOnly> { .init(.allowedValues, elements: { $0 }) }
        public var criticalValue: Attribute<AttributeValue<Element>, ReadOnly> { .init(.criticalValue) { $0 } }
        public var labelValue: Attribute<Double, ReadOnly> { .init(.labelValue, decoding: \.number) }
        public var maxValue: Attribute<AttributeValue<Element>, ReadOnly> { .init(.maxValue) { $0 } }
        public var minValue: Attribute<AttributeValue<Element>, ReadOnly> { .init(.minValue) { $0 } }
        public var value: Attribute<AttributeValue<Element>, ReadWrite<AttributeValue<Element>>> { .init(.value) }
        public var valueDescription: Attribute<String, ReadOnly> { .init(.valueDescription, decoding: \.string) }
        public var valueIncrement: Attribute<AttributeValue<Element>, ReadOnly> { .init(.valueIncrement) { $0 } }
        public var valueWraps: Attribute<Bool, ReadOnly> { .init(.valueWraps) }
        public var warningValue: Attribute<AttributeValue<Element>, ReadOnly> { .init(.warningValue) { $0 } }

        // --- [TEXT]

        public var insertionPointLineNumber: Attribute<Int, ReadOnly> { .init(.insertionPointLineNumber, decoding: \.index) }
        public var markedTextRange: Attribute<Range<Int>, ReadOnly> { .init(.textInputMarkedRangeAttribute, decoding: \.characterRange) }
        public var numberOfCharacters: Attribute<Int, ReadOnly> { .init(.numberOfCharacters, decoding: \.index) }
        public var selectedText: Attribute<String, ReadWrite<String>> { .init(.selectedText, case: \.text) }
        public var selectedTextRange: Attribute<Range<Int>, ReadWrite<Range<Int>>> { .init(.selectedTextRange, decoding: \.characterRange, encoding: AttributeValue.characterRange(_:)) }
        public var selectedTextRanges: Attribute<[Range<Int>], ReadWrite<[Range<Int>]>> { .init(.selectedTextRanges, elements: \.characterRange, encoding: AttributeValue.characterRange(_:)) }
        public var sharedCharacterRange: Attribute<Range<Int>, ReadOnly> { .init(.sharedCharacterRange, decoding: \.characterRange) }
        public var sharedTextUIElements: Attribute<[Element], ReadOnly> { .init(.sharedTextUIElements) }
        public var visibleCharacterRange: Attribute<Range<Int>, ReadOnly> { .init(.visibleCharacterRange, decoding: \.characterRange) }

        // --- [STATE]

        public var alternateUIVisible: Attribute<Bool, ReadOnly> { .init(.alternateUIVisible) }
        public var containsProtectedContent: Attribute<Bool, ReadOnly> { .init(.containsProtectedContent) }
        public var edited: Attribute<Bool, ReadOnly> { .init(.edited) }
        public var elementBusy: Attribute<Bool, ReadWrite<Bool>> { .init(.init(rawValue: kAXElementBusyAttribute)) }
        public var enabled: Attribute<Bool, ReadOnly> { .init(.enabled) }
        public var enhancedUserInterface: Attribute<Bool, ReadWrite<Bool>> { .init(.enhancedUserInterface) }
        public var expanded: Attribute<Bool, ReadWrite<Bool>> { .init(.expanded) }
        public var focused: Attribute<Bool, ReadWrite<Bool>> { .init(.focused) }
        public var frontmost: Attribute<Bool, ReadWrite<Bool>> { .init(.frontmost) }
        public var fullScreen: Attribute<Bool, ReadWrite<Bool>> { .init(.fullScreen) }
        public var hidden: Attribute<Bool, ReadWrite<Bool>> { .init(.hidden) }
        public var isApplicationRunning: Attribute<Bool, ReadOnly> { .init(.init(rawValue: kAXIsApplicationRunningAttribute)) }
        public var main: Attribute<Bool, ReadWrite<Bool>> { .init(.main) }
        public var manualAccessibility: Attribute<Bool, ReadWrite<Bool>> { .init(.manualAccessibility) }
        public var minimized: Attribute<Bool, ReadWrite<Bool>> { .init(.minimized) }
        public var modal: Attribute<Bool, ReadOnly> { .init(.modal) }
        public var required: Attribute<Bool, ReadOnly> { .init(.required) }
        public var selected: Attribute<Bool, ReadWrite<Bool>> { .init(.selected) }

        // --- [GEOMETRY]

        public var activationPoint: Attribute<CGPoint, ReadOnly> { .init(.activationPoint, decoding: \.point) }
        public var contentSize: Attribute<CGSize, ReadOnly> { .init(.contentSize, decoding: \.size) }
        public var frame: Attribute<CGRect, ReadOnly> { .init(ax_frame_attribute(), decoding: \.rect) }
        public var position: Attribute<CGPoint, ReadWrite<CGPoint>> { .init(.position, case: \.point) }
        public var size: Attribute<CGSize, ReadWrite<CGSize>> { .init(.size, case: \.size) }

        // --- [RELATIONSHIPS]

        public var children: Attribute<[Element], ReadOnly> { .init(.children) }
        public var childrenInNavigationOrder: Attribute<[Element], ReadOnly> { .init(.childrenInNavigationOrderAttribute) }
        public var contents: Attribute<[Element], ReadOnly> { .init(.contents) }
        public var labelUIElements: Attribute<[Element], ReadOnly> { .init(.labelUIElements) }
        public var linkedUIElements: Attribute<[Element], ReadOnly> { .init(.linkedUIElements) }
        public var nextContents: Attribute<[Element], ReadOnly> { .init(.nextContents) }
        public var parent: Attribute<Element, ReadOnly> { .init(.parent) }
        public var previousContents: Attribute<[Element], ReadOnly> { .init(.previousContents) }
        public var sections: Attribute<[[String: AttributeValue<Element>]], ReadOnly> { .init(.sections, elements: \.record) }
        public var selectedChildren: Attribute<[Element], ReadWrite<[Element]>> { .init(.selectedChildren) }
        public var servesAsTitleForUIElements: Attribute<[Element], ReadOnly> { .init(.servesAsTitleForUIElements) }
        public var titleUIElement: Attribute<Element, ReadOnly> { .init(.titleUIElement) }
        public var topLevelUIElement: Attribute<Element, ReadOnly> { .init(.topLevelUIElement) }
        public var visibleChildren: Attribute<[Element], ReadOnly> { .init(.visibleChildren) }

        // --- [APPLICATIONS_AND_WINDOWS]

        public var focusedApplication: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXFocusedApplicationAttribute)) }
        public var focusedUIElement: Attribute<Element, ReadOnly> { .init(.focusedUIElement) }
        public var focusedWindow: Attribute<Element, ReadWrite<Element>> { .init(.focusedWindow) }
        public var mainWindow: Attribute<Element, ReadWrite<Element>> { .init(.mainWindow) }
        public var sharedFocusElements: Attribute<[Element], ReadOnly> { .init(.sharedFocusElements) }
        public var window: Attribute<Element, ReadOnly> { .init(.window) }
        public var windows: Attribute<[Element], ReadOnly> { .init(.windows) }

        // --- [CONTROLS]

        public var cancelButton: Attribute<Element, ReadOnly> { .init(.cancelButton) }
        public var clearButton: Attribute<Element, ReadOnly> { .init(.clearButton) }
        public var closeButton: Attribute<Element, ReadOnly> { .init(.closeButton) }
        public var decrementButton: Attribute<Element, ReadOnly> { .init(.decrementButton) }
        public var defaultButton: Attribute<Element, ReadOnly> { .init(.defaultButton) }
        public var fullScreenButton: Attribute<Element, ReadOnly> { .init(.fullScreenButton) }
        public var growArea: Attribute<Element, ReadOnly> { .init(.growArea) }
        public var handles: Attribute<[Element], ReadOnly> { .init(.handles) }
        public var horizontalScrollBar: Attribute<Element, ReadOnly> { .init(.horizontalScrollBar) }
        public var incrementButton: Attribute<Element, ReadOnly> { .init(.incrementButton) }
        public var incrementor: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXIncrementorAttribute)) }
        public var minimizeButton: Attribute<Element, ReadOnly> { .init(.minimizeButton) }
        public var overflowButton: Attribute<Element, ReadOnly> { .init(.overflowButton) }
        public var proxy: Attribute<Element, ReadOnly> { .init(.proxy) }
        public var searchButton: Attribute<Element, ReadOnly> { .init(.searchButton) }
        public var searchMenu: Attribute<Element, ReadOnly> { .init(.searchMenu) }
        public var splitters: Attribute<[Element], ReadOnly> { .init(.splitters) }
        public var tabs: Attribute<[Element], ReadOnly> { .init(.tabs) }
        public var toolbarButton: Attribute<Element, ReadOnly> { .init(.toolbarButton) }
        public var verticalScrollBar: Attribute<Element, ReadOnly> { .init(.verticalScrollBar) }
        public var zoomButton: Attribute<Element, ReadOnly> { .init(.zoomButton) }

        // --- [DATE_AND_TIME_FIELDS]

        public var ampmField: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXAMPMFieldAttribute)) }
        public var dayField: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXDayFieldAttribute)) }
        public var hourField: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXHourFieldAttribute)) }
        public var minuteField: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMinuteFieldAttribute)) }
        public var monthField: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMonthFieldAttribute)) }
        public var secondField: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXSecondFieldAttribute)) }
        public var yearField: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXYearFieldAttribute)) }

        // --- [MEASUREMENT]

        public var horizontalUnitDescription: Attribute<String, ReadOnly> { .init(.horizontalUnitDescription, decoding: \.text) }
        public var horizontalUnits: Attribute<NSAccessibility.RulerUnitValue, ReadOnly> { .init(.horizontalUnits) }
        public var markerType: Attribute<NSAccessibility.RulerMarkerTypeValue, ReadOnly> { .init(.markerType) }
        public var markerTypeDescription: Attribute<String, ReadOnly> { .init(.markerTypeDescription, decoding: \.text) }
        public var markerUIElements: Attribute<[Element], ReadOnly> { .init(.markerUIElements) }
        public var unitDescription: Attribute<String, ReadOnly> { .init(.unitDescription, decoding: \.text) }
        public var units: Attribute<NSAccessibility.RulerUnitValue, ReadOnly> { .init(.units) }
        public var verticalUnitDescription: Attribute<String, ReadOnly> { .init(.verticalUnitDescription, decoding: \.text) }
        public var verticalUnits: Attribute<NSAccessibility.RulerUnitValue, ReadOnly> { .init(.verticalUnits) }

        // --- [MENUS]

        public var extrasMenuBar: Attribute<Element, ReadOnly> { .init(.extrasMenuBar) }
        public var menuBar: Attribute<Element, ReadOnly> { .init(.menuBar) }
        public var menuItemCmdChar: Attribute<String, ReadOnly> { .init(.menuItemCmdChar, decoding: \.text) }
        public var menuItemCmdGlyph: Attribute<Int, ReadOnly> { .init(.menuItemCmdGlyph, decoding: \.index) }
        public var menuItemCmdModifiers: Attribute<AXMenuItemModifiers, ReadOnly> { .init(.menuItemCmdModifiers) { $0.index.flatMap(UInt32.init(exactly:)).map(AXMenuItemModifiers.init(rawValue:)) } }
        public var menuItemCmdVirtualKey: Attribute<Int, ReadOnly> { .init(.menuItemCmdVirtualKey, decoding: \.index) }
        public var menuItemMarkChar: Attribute<String, ReadOnly> { .init(.menuItemMarkChar, decoding: \.text) }
        public var menuItemPrimaryUIElement: Attribute<Element, ReadOnly> { .init(.menuItemPrimaryUIElement) }
        public var shownMenu: Attribute<Element, ReadOnly> { .init(.shownMenu) }

        // --- [TABLES_AND_OUTLINES]

        public var columnCount: Attribute<Int, ReadOnly> { .init(.columnCount, decoding: \.index) }
        public var columnHeaderUIElements: Attribute<[Element], ReadOnly> { .init(.columnHeaderUIElements) }
        public var columnIndexRange: Attribute<Range<Int>, ReadOnly> { .init(.columnIndexRange, decoding: \.characterRange) }
        public var columns: Attribute<[Element], ReadOnly> { .init(.columns) }
        public var columnTitles: Attribute<[Element], ReadOnly> { .init(.columnTitles) }
        public var disclosedByRow: Attribute<Element, ReadOnly> { .init(.disclosedByRow) }
        public var disclosedRows: Attribute<[Element], ReadOnly> { .init(.disclosedRows) }
        public var disclosing: Attribute<Bool, ReadWrite<Bool>> { .init(.disclosing) }
        public var disclosureLevel: Attribute<Int, ReadOnly> { .init(.disclosureLevel, decoding: \.index) }
        public var header: Attribute<Element, ReadOnly> { .init(.header) }
        public var index: Attribute<Int, ReadOnly> { .init(.index, decoding: \.index) }
        public var orderedByRow: Attribute<Bool, ReadOnly> { .init(.orderedByRow) }
        public var rowCount: Attribute<Int, ReadOnly> { .init(.rowCount, decoding: \.index) }
        public var rowHeaderUIElements: Attribute<[Element], ReadOnly> { .init(.rowHeaderUIElements) }
        public var rowIndexRange: Attribute<Range<Int>, ReadOnly> { .init(.rowIndexRange, decoding: \.characterRange) }
        public var rows: Attribute<[Element], ReadOnly> { .init(.rows) }
        public var selectedCells: Attribute<[Element], ReadWrite<[Element]>> { .init(.selectedCells) }
        public var selectedColumns: Attribute<[Element], ReadWrite<[Element]>> { .init(.selectedColumns) }
        public var selectedRows: Attribute<[Element], ReadWrite<[Element]>> { .init(.selectedRows) }
        public var visibleCells: Attribute<[Element], ReadOnly> { .init(.visibleCells) }
        public var visibleColumns: Attribute<[Element], ReadOnly> { .init(.visibleColumns) }
        public var visibleRows: Attribute<[Element], ReadOnly> { .init(.visibleRows) }

        // --- [WEB_CONTENT]

        public var accessKey: Attribute<String, ReadOnly> { .init(.init(rawValue: kAXAccessKeyAttribute), decoding: \.text) }
        public var activeElement: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXActiveElementAttribute)) }
        public var ariaAtomic: Attribute<Bool, ReadOnly> { .init(.init(rawValue: kAXARIAAtomicAttribute)) }
        public var ariaColumnCount: Attribute<Int, ReadOnly> { .init(.init(rawValue: kAXARIAColumnCountAttribute), decoding: \.integer) }
        public var ariaColumnIndex: Attribute<Int, ReadOnly> { .init(.init(rawValue: kAXARIAColumnIndexAttribute), decoding: \.index) }
        public var ariaCurrent: Attribute<String, ReadOnly> { .init(.ariaCurrent, decoding: \.text) }
        public var ariaLive: Attribute<String, ReadOnly> { .init(.init(rawValue: kAXARIALiveAttribute), decoding: \.text) }
        public var ariaPosInSet: Attribute<Int, ReadOnly> { .init(.ariaPosInSet, decoding: \.index) }
        public var ariaRelevant: Attribute<String, ReadOnly> { .init(.init(rawValue: kAXARIARelevantAttribute), decoding: \.text) }
        public var ariaRowCount: Attribute<Int, ReadOnly> { .init(.ariaRowCount, decoding: \.integer) }
        public var ariaRowIndex: Attribute<Int, ReadOnly> { .init(.init(rawValue: kAXARIARowIndexAttribute), decoding: \.index) }
        public var ariaSetSize: Attribute<Int, ReadOnly> { .init(.ariaSetSize, decoding: \.integer) }
        public var blockQuoteLevel: Attribute<Int, ReadOnly> { .init(.blockQuoteLevelAttribute, decoding: \.index) }
        public var brailleLabel: Attribute<String, ReadOnly> { .init(.init(rawValue: kAXBrailleLabelAttribute), decoding: \.text) }
        public var brailleRoleDescription: Attribute<String, ReadOnly> { .init(.init(rawValue: kAXBrailleRoleDescriptionAttribute), decoding: \.text) }
        public var dateTimeValue: Attribute<String, ReadOnly> { .init(.init(rawValue: kAXDatetimeValueAttribute), decoding: \.text) }
        public var describedBy: Attribute<[Element], ReadOnly> { .init(.init(rawValue: kAXDescribedByAttribute)) }
        public var domClassList: Attribute<[String], ReadOnly> { .init(.init(rawValue: kAXDOMClassListAttribute), elements: \.text) }
        public var domIdentifier: Attribute<String, ReadOnly> { .init(.domIdentifier, decoding: \.text) }
        public var dropEffects: Attribute<[String], ReadOnly> { .init(.init(rawValue: kAXDropEffectsAttribute), elements: \.text) }
        public var editableAncestor: Attribute<Element, ReadOnly> { .init(.editableAncestor) }
        public var errorMessageElements: Attribute<[Element], ReadOnly> { .init(.init(rawValue: kAXErrorMessageElementsAttribute)) }
        public var expandedTextValue: Attribute<String, ReadOnly> { .init(.init(rawValue: kAXExpandedTextValueAttribute), decoding: \.text) }
        public var focusableAncestor: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXFocusableAncestorAttribute)) }
        public var grabbed: Attribute<Bool, ReadOnly> { .init(.init(rawValue: kAXGrabbedAttribute)) }
        public var hasPopup: Attribute<Bool, ReadOnly> { .init(.hasPopup) }
        public var headingLevel: Attribute<Int, ReadOnly> { .init(.headingLevelAttribute, decoding: \.index) }
        public var highestEditableAncestor: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXHighestEditableAncestorAttribute)) }
        public var inlineText: Attribute<Bool, ReadOnly> { .init(.init(rawValue: kAXInlineTextAttribute)) }
        public var invalid: Attribute<String, ReadOnly> { .init(.invalid, decoding: \.text) }
        public var keyShortcuts: Attribute<String, ReadOnly> { .init(.init(rawValue: kAXKeyShortcutsAttribute), decoding: \.text) }
        public var linkUIElements: Attribute<[Element], ReadOnly> { .init(.init(rawValue: kAXLinkUIElementsAttribute)) }
        public var loaded: Attribute<Bool, ReadOnly> { .init(.loaded) }
        public var loadingProgress: Attribute<Double, ReadOnly> { .init(.loadingProgress, decoding: \.number) }
        public var owns: Attribute<[Element], ReadOnly> { .init(.init(rawValue: kAXOwnsAttribute)) }
        public var popupValue: Attribute<String, ReadOnly> { .init(.popupValue, decoding: \.text) }
        public var valueAutofillAvailable: Attribute<Bool, ReadOnly> { .init(.init(rawValue: kAXValueAutofillAvailableAttribute)) }
        public var visited: Attribute<Bool, ReadOnly> { .init(.visitedAttribute) }

        // --- [MATH]

        public var mathBase: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMathBaseAttribute)) }
        public var mathFencedClose: Attribute<String, ReadOnly> { .init(.init(rawValue: kAXMathFencedCloseAttribute), decoding: \.text) }
        public var mathFencedOpen: Attribute<String, ReadOnly> { .init(.init(rawValue: kAXMathFencedOpenAttribute), decoding: \.text) }
        public var mathFractionDenominator: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMathFractionDenominatorAttribute)) }
        public var mathFractionNumerator: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMathFractionNumeratorAttribute)) }
        public var mathLineThickness: Attribute<Int, ReadOnly> { .init(.init(rawValue: kAXMathLineThicknessAttribute), decoding: \.integer) }
        public var mathOver: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMathOverAttribute)) }
        public var mathPostscripts: Attribute<[[String: AttributeValue<Element>]], ReadOnly> { .init(.init(rawValue: kAXMathPostscriptsAttribute), elements: \.record) }
        public var mathPrescripts: Attribute<[[String: AttributeValue<Element>]], ReadOnly> { .init(.init(rawValue: kAXMathPrescriptsAttribute), elements: \.record) }
        public var mathRootIndex: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMathRootIndexAttribute)) }
        public var mathRootRadicand: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMathRootRadicandAttribute)) }
        public var mathSubscript: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMathSubscriptAttribute)) }
        public var mathSuperscript: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMathSuperscriptAttribute)) }
        public var mathUnder: Attribute<Element, ReadOnly> { .init(.init(rawValue: kAXMathUnderAttribute)) }

        // --- [ACTIONS]

        public var cancel: NSAccessibility.Action { .cancel }
        public var confirm: NSAccessibility.Action { .confirm }
        public var decrement: NSAccessibility.Action { .decrement }
        public var delete: NSAccessibility.Action { .delete }
        public var increment: NSAccessibility.Action { .increment }
        public var pick: NSAccessibility.Action { .pick }
        public var press: NSAccessibility.Action { .press }
        public var raise: NSAccessibility.Action { .raise }
        public var scrollToVisible: NSAccessibility.Action { .scrollToVisibleAction }
        public var showAlternateUI: NSAccessibility.Action { .showAlternateUI }
        public var showDefaultUI: NSAccessibility.Action { .showDefaultUI }
        public var showMenu: NSAccessibility.Action { .showMenu }
    }

    public struct Capabilities: Sendable {
        public enum Kind: CaseIterable, Hashable, Sendable {
            case attributes
            case parameterizedAttributes
            case actions
        }

        public let attributeNames: Result<[NSAccessibility.Attribute], AccessibilityError>?
        public let parameterizedAttributeNames: Result<Set<NSAccessibility.ParameterizedAttribute>, AccessibilityError>?
        public let actionNames: Result<[NSAccessibility.Action], AccessibilityError>?

        fileprivate init(_ requested: Set<Kind>, on raw: AXUIElement, file: StaticString, line: UInt) {
            func discover<Value>(_ kind: Kind, _ read: (ContinuousClock.Instant?) throws(AccessibilityError) -> Value) -> Result<Value, AccessibilityError>? {
                requested.contains(kind) ? Result { () throws(AccessibilityError) in try read(ProcessRequests.deadline) }.mapError { $0.located(file: file, line: line) } : nil
            }
            attributeNames = discover(.attributes, raw.attributeNames(until:))
            parameterizedAttributeNames = discover(.parameterizedAttributes, raw.parameterizedAttributes(until:))
            actionNames = discover(.actions, raw.actions(until:))
        }

        public var attributes: [NSAccessibility.Attribute] { attributeNames?[case: \.success] ?? [] }
        public var parameterizedAttributes: Set<NSAccessibility.ParameterizedAttribute> { parameterizedAttributeNames?[case: \.success] ?? [] }
        public var actions: [NSAccessibility.Action] { actionNames?[case: \.success] ?? [] }
    }

    public struct Action: Sendable {
        public let name: NSAccessibility.Action
        public let element: Element

        public func callAsFunction(priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) {
            try await element.perform(name, priority: priority, timeout: timeout, file: file, line: line)
        }

        public func description(
            priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> String? {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.describedAction(name) }
        }
    }

    static let names = Names()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {

    // --- [BINDINGS]

    public subscript<Value, Access>(dynamicMember name: KeyPath<Names, Attribute<Value, Access>>) -> Attribute<Value, Access>.Binding { attribute(Self.names[keyPath: name]) }
    public subscript(dynamicMember name: KeyPath<Names, NSAccessibility.Action>) -> Action { action(Self.names[keyPath: name]) }

    public func attribute<Value, Access>(_ attribute: Attribute<Value, Access>) -> Attribute<Value, Access>.Binding { .init(attribute: attribute, element: self) }
    public func attribute(_ name: NSAccessibility.Attribute) -> Attribute<AttributeValue<Element>, ReadWrite<AttributeValue<Element>>>.Binding { attribute(Attribute(name)) }
    public func action(_ name: NSAccessibility.Action) -> Action { .init(name: name, element: self) }

    public func capabilities(
        _ requested: Set<Capabilities.Kind> = Set(Capabilities.Kind.allCases), priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID,
        line: UInt = #line
    ) async throws(AccessibilityError) -> Capabilities {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { raw in Capabilities(requested, on: raw, file: file, line: line) }
    }

    // --- [BATCH_READS]

    public func values<each Value: Sendable, each Access: Sendable>(
        _ names: repeat KeyPath<Names, Attribute<each Value, each Access>>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false,
        file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> (repeat each Value) {
        try await values(repeat Self.names[keyPath: each names], priority: priority, timeout: timeout, retryingOmissions: retryingOmissions, file: file, line: line)
    }

    public func values<each Value: Sendable, each Access: Sendable>(
        _ attributes: repeat Attribute<each Value, each Access>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false,
        file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> (repeat each Value) {
        let replies = try await observations(repeat each attributes, priority: priority, timeout: timeout, retryingOmissions: retryingOmissions, file: file, line: line)
        return (repeat try (each replies).get())
    }

    public func observations<each Value: Sendable, each Access: Sendable>(
        _ names: repeat KeyPath<Names, Attribute<each Value, each Access>>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false,
        file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> (repeat Result<each Value, AccessibilityError>) {
        try await observations(repeat Self.names[keyPath: each names], priority: priority, timeout: timeout, retryingOmissions: retryingOmissions, file: file, line: line)
    }

    public func observations<each Value: Sendable, each Access: Sendable>(
        _ keys: repeat Attribute<each Value, each Access>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false, file: StaticString = #fileID,
        line: UInt = #line
    ) async throws(AccessibilityError) -> (repeat Result<each Value, AccessibilityError>) {
        var requested: [NSAccessibility.Attribute] = []
        repeat requested.append((each keys).name)
        let replies = try await observations(of: requested, priority: priority, timeout: timeout, retryingOmissions: retryingOmissions, file: file, line: line)
        var slots = replies.makeIterator()
        return (repeat (each keys).decoded(slots.next()?.observation, file: file, line: line))
    }

    public func observations(
        of names: [NSAccessibility.Attribute], priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false, file: StaticString = #fileID,
        line: UInt = #line
    ) async throws(AccessibilityError) -> [(name: NSAccessibility.Attribute, observation: Result<AttributeValue<Element>, AccessibilityError>)] {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
            let reply = try raw.attributes(names, recovery: AttributeRecovery(retryingOmissions: retryingOmissions), until: ProcessRequests.deadline).answered()
            return reply.ordered.map { name, observation in
                let result: Result<AttributeValue<Element>, AccessibilityError> =
                    switch reply.slotErrors[name] {
                    case let error?: .failure(error)
                    case nil: Result { () throws(AccessibilityError) in try client.bind(observation.requiredValue(process: reply.process)) }
                    }
                return (name, result.mapError { $0.located(file: file, line: line) })
            }
        }
    }

    // --- [MUTATIONS]

    package func set<Value>(
        _ attribute: Attribute<Value, ReadWrite<Value>>, to value: Value, priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) {
        try await reading(priority: priority, call: .action, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
            try raw.set(attribute.name, to: client.resolveHandles(in: attribute.access.encode(value)))
        }
    }

    package func perform(
        _ action: NSAccessibility.Action, priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) { try await reading(priority: priority, call: .action, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.perform(action) } }

    // --- [REQUESTS]

    func reading<Value: Sendable>(
        priority: AccessibilityClient.Priority, call: AccessibilityCall = .read, timeout: Duration?, file: StaticString, line: UInt,
        _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        do throws(AccessibilityError) { return try await access(priority: priority, call: call, timeout: timeout, operation) } catch { throw error.located(file: file, line: line) }
    }

    func handle(in client: AccessibilityClient, relativeTo parent: Element? = nil) throws(AccessibilityError) -> AXElementHandle {
        switch (self.client === client, parent) {
        case (false, _): throw .notOpen
        case (true, let parent?) where process == nil || process != parent.process || owner != parent.owner: throw .notOpen
        case (true, _):
            _ = try receiver()
            return AXElementHandle(rawValue)
        }
    }
}

extension AccessibilityClient {
    func bind(_ value: AttributeValue<AXElementHandle>) throws(AccessibilityError) -> AttributeValue<Element> { try value.map { handle throws(AccessibilityError) in try bind(handle.element) } }

    func resolveHandles(in value: AttributeValue<Element>) throws(AccessibilityError) -> AttributeValue<AXElementHandle> {
        try value.map { target throws(AccessibilityError) in try target.handle(in: self) }
    }
}

extension Optional {
    package func required(or failure: @autoclosure () -> AccessibilityError = .malformed) throws(AccessibilityError) -> Wrapped {
        switch self {
        case let value?: value
        case nil: throw failure()
        }
    }
}
