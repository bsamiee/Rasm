public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import CasePathsCore
public import CoreGraphics
public import Encoding
public import Foundation
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

extension Element {
    public struct DateTimeComponents: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let hourMinute = Self(rawValue: UInt(NSAccessibilityHourMinuteDateTimeComponentsFlag))
        public static let hourMinuteSecond = Self(rawValue: UInt(NSAccessibilityHourMinuteSecondDateTimeComponentsFlag))
        public static let yearMonth = Self(rawValue: UInt(NSAccessibilityYearMonthDateTimeComponentsFlag))
        public static let yearMonthDay = Self(rawValue: UInt(NSAccessibilityYearMonthDayDateTimeComponentsFlag))
    }

    public enum LiveRegion: String, AttributeCodable { case off, polite, assertive }
    public enum RelevantChange: String, Sendable { case additions, removals, text, all }
    public enum CurrentItem: String, AttributeCodable { case page, step, location, date, time, `true`, `false` }
    public enum InvalidState: String, AttributeCodable { case grammar, spelling, `true`, `false` }
    public enum Popup: String, AttributeCodable { case menu, listbox, tree, grid, dialog, `true`, `false` }

    public struct Names: Sendable {
        public static let scalarRelationships = names(
            Element.self, \.parent, \.titleUIElement, \.topLevelUIElement, \.focusedApplication, \.focusedUIElement, \.focusedWindow, \.mainWindow, \.window, \.cancelButton, \.clearButton,
            \.closeButton, \.decrementButton, \.defaultButton, \.fullScreenButton, \.growArea, \.horizontalScrollBar, \.incrementButton, \.incrementor, \.minimizeButton, \.overflowButton, \.proxy,
            \.searchButton, \.searchMenu, \.toolbarButton, \.verticalScrollBar, \.zoomButton, \.ampmField, \.dayField, \.hourField, \.minuteField, \.monthField, \.secondField, \.yearField,
            \.extrasMenuBar, \.menuBar, \.menuItemPrimaryUIElement, \.shownMenu, \.shownMenuUIElement, \.disclosedByRow, \.header, \.activeElement, \.editableAncestor, \.focusableAncestor,
            \.highestEditableAncestor, \.mathBase, \.mathFractionDenominator, \.mathFractionNumerator, \.mathOver, \.mathRootIndex, \.mathSubscript, \.mathSuperscript, \.mathUnder,
            \.markerGroupUIElement)

        static let arrayAttributes = Set(
            [
                names(
                    [Element].self, \.sharedTextUIElements, \.children, \.childrenInNavigationOrder, \.contents, \.labelUIElements, \.linkedUIElements, \.nextContents, \.previousContents,
                    \.selectedChildren, \.servesAsTitleForUIElements, \.visibleChildren, \.sharedFocusElements, \.windows, \.handles, \.splitters, \.tabs, \.markerUIElements, \.columnHeaderUIElements,
                    \.columns, \.columnTitles, \.disclosedRows, \.rowHeaderUIElements, \.rows, \.selectedCells, \.selectedColumns, \.selectedRows, \.visibleCells, \.visibleColumns, \.visibleRows,
                    \.describedBy, \.errorMessageElements, \.linkUIElements, \.owns, \.mathRootRadicand), names([String].self, \.domClassList, \.dropEffects, \.userInputLabels),
                names([[String: AttributeValue<Element>]].self, \.mathPostscripts, \.mathPrescripts), names([AttributedText<Element>].self, \.attributedUserInputLabels),
                names([AttributeValue<Element>].self, \.allowedValues), names([Double].self, \.markerValues), names([ElementSnapshot<Element>.Section].self, \.sections),
                names([Range<Int>].self, \.selectedTextRanges)
            ].joined())

        private static func names<Value: Sendable>(_: Value.Type, _ keys: KeyPath<Self, Attribute<Value>>...) -> Set<NSAccessibility.Attribute> { Set(keys.map { Element.names[keyPath: $0].name }) }

        public init() {}

        // --- [IDENTITY]

        public var attributedDescription: Attribute<AttributedText<Element>> { .init(.attributedDescription) }
        public var attributedUserInputLabels: Attribute<[AttributedText<Element>]> { .init(.attributedUserInputLabels) }
        public var className: Attribute<String> { .init(.init(rawValue: kAXClassNameAttribute)) }
        public var document: Attribute<URL> { .init(.document, .init(\.documentURL, encoding: { .text(value: $0.absoluteString) })) }
        public var embeddedImageDescription: Attribute<String> { .init(.embeddedImageDescriptionAttribute) }
        public var filename: Attribute<String> { .init(.filename) }
        public var help: Attribute<String> { .init(.help) }
        public var identifier: Attribute<String> { .init(.identifier) }
        public var language: Attribute<Locale.Language> { .init(.languageAttribute) }
        public var localizedDescription: Attribute<String> { .init(.description) }
        public var orientation: Attribute<NSAccessibility.OrientationValue> { .init(.orientation) }
        public var placeholderValue: Attribute<String> { .init(.placeholderValue) }
        public var preferredLanguage: Attribute<Locale.Language> { .init(.preferredLanguage) }
        public var role: Attribute<NSAccessibility.Role> { .init(.role) }
        public var roleDescription: Attribute<String> { .init(.roleDescription) }
        public var sortDirection: Attribute<NSAccessibility.SortDirectionValue> { .init(.sortDirection) }
        public var subrole: Attribute<NSAccessibility.Subrole> { .init(.subrole) }
        public var title: Attribute<String> { .init(.title) }
        public var url: Attribute<URL> { .init(.url) }
        public var userInputLabels: Attribute<[String]> { .init(.userInputLabels) }

        // --- [VALUES]

        public var allowedValues: Attribute<[AttributeValue<Element>]> { .init(.allowedValues) }
        public var criticalValue: Attribute<AttributeValue<Element>> { .init(.criticalValue) }
        public var labelValue: Attribute<Double> { .init(.labelValue) }
        public var maxValue: Attribute<AttributeValue<Element>> { .init(.maxValue) }
        public var minValue: Attribute<AttributeValue<Element>> { .init(.minValue) }
        public var value: Attribute<AttributeValue<Element>> { .init(.value) }
        public var valueDescription: Attribute<String> { .init(.valueDescription) }
        public var valueIncrement: Attribute<AttributeValue<Element>> { .init(.valueIncrement) }
        public var valueWraps: Attribute<Bool> { .init(.valueWraps) }
        public var warningValue: Attribute<AttributeValue<Element>> { .init(.warningValue) }

        // --- [TEXT]

        public var insertionPointLineNumber: Attribute<Int> { .init(.insertionPointLineNumber, .index) }
        public var visibleText: Attribute<String> { .init(.init(rawValue: kAXVisibleTextAttribute)) }
        public var isEditable: Attribute<Bool> { .init(.init(rawValue: kAXIsEditableAttribute)) }
        public var markedTextRange: Attribute<Range<Int>> { .init(.textInputMarkedRangeAttribute) }
        public var numberOfCharacters: Attribute<Int> { .init(.numberOfCharacters, .index) }
        public var selectedText: Attribute<String> { .init(.selectedText) }
        public var selectedTextRange: Attribute<Range<Int>> { .init(.selectedTextRange) }
        public var selectedTextRanges: Attribute<[Range<Int>]> { .init(.selectedTextRanges) }
        public var sharedCharacterRange: Attribute<Range<Int>> { .init(.sharedCharacterRange) }
        public var sharedTextUIElements: Attribute<[Element]> { .init(.sharedTextUIElements) }
        public var visibleCharacterRange: Attribute<Range<Int>> { .init(.visibleCharacterRange) }

        // --- [FLAGS]

        public var alternateUIVisible: Attribute<Bool> { .init(.alternateUIVisible) }
        public var containsProtectedContent: Attribute<Bool> { .init(.containsProtectedContent) }
        public var edited: Attribute<Bool> { .init(.edited) }
        public var elementBusy: Attribute<Bool> { .init(.init(rawValue: kAXElementBusyAttribute)) }
        public var enabled: Attribute<Bool> { .init(.enabled) }
        public var enhancedUserInterface: Attribute<Bool> { .init(.enhancedUserInterface) }
        public var expanded: Attribute<Bool> { .init(.expanded) }
        public var focused: Attribute<Bool> { .init(.focused) }
        public var frontmost: Attribute<Bool> { .init(.frontmost) }
        public var fullScreen: Attribute<Bool> { .init(.fullScreen) }
        public var hidden: Attribute<Bool> { .init(.hidden) }
        public var isApplicationRunning: Attribute<Bool> { .init(.init(rawValue: kAXIsApplicationRunningAttribute)) }
        public var main: Attribute<Bool> { .init(.main) }
        public var manualAccessibility: Attribute<Bool> { .init(.manualAccessibility) }
        public var minimized: Attribute<Bool> { .init(.minimized) }
        public var modal: Attribute<Bool> { .init(.modal) }
        public var required: Attribute<Bool> { .init(.required) }
        public var selected: Attribute<Bool> { .init(.selected) }
        public var supportsEventProcessedNotification: Attribute<Bool> { .init(.supportsEventProcessedNotification) }
        public var supportsMainThreadIdleNotification: Attribute<Bool> { .init(.supportsMainThreadIdleNotification) }

        // --- [GEOMETRY]

        public var path: Attribute<[PathElement]> { .init(.pathAttribute, .init(case: \.path)) }
        public var activationPoint: Attribute<CGPoint> { .init(.activationPoint) }
        public var contentSize: Attribute<CGSize> { .init(.contentSize) }
        public var frame: Attribute<CGRect> { .init(.frame) }
        public var position: Attribute<CGPoint> { .init(.position) }
        public var size: Attribute<CGSize> { .init(.size) }

        // --- [RELATIONSHIPS]

        public var children: Attribute<[Element]> { .init(.children) }
        public var childrenInNavigationOrder: Attribute<[Element]> { .init(.childrenInNavigationOrderAttribute) }
        public var contents: Attribute<[Element]> { .init(.contents) }
        public var labelUIElements: Attribute<[Element]> { .init(.labelUIElements) }
        public var linkedUIElements: Attribute<[Element]> { .init(.linkedUIElements) }
        public var nextContents: Attribute<[Element]> { .init(.nextContents) }
        public var parent: Attribute<Element> { .init(.parent) }
        public var previousContents: Attribute<[Element]> { .init(.previousContents) }
        public var sections: Attribute<[ElementSnapshot<Element>.Section]> { .init(.sections) }
        public var selectedChildren: Attribute<[Element]> { .init(.selectedChildren, requiresPeer: true) }
        public var servesAsTitleForUIElements: Attribute<[Element]> { .init(.servesAsTitleForUIElements) }
        public var titleUIElement: Attribute<Element> { .init(.titleUIElement) }
        public var topLevelUIElement: Attribute<Element> { .init(.topLevelUIElement) }
        public var visibleChildren: Attribute<[Element]> { .init(.visibleChildren) }

        // --- [APPLICATIONS_AND_WINDOWS]

        public var focusedApplication: Attribute<Element> { .init(.init(rawValue: kAXFocusedApplicationAttribute)) }
        public var focusedUIElement: Attribute<Element> { .init(.focusedUIElement) }
        public var focusedWindow: Attribute<Element> { .init(.focusedWindow) }
        public var mainWindow: Attribute<Element> { .init(.mainWindow) }
        public var sharedFocusElements: Attribute<[Element]> { .init(.sharedFocusElements) }
        public var window: Attribute<Element> { .init(.window) }
        public var windows: Attribute<[Element]> { .init(.windows) }

        // --- [CONTROLS]

        public var cancelButton: Attribute<Element> { .init(.cancelButton) }
        public var clearButton: Attribute<Element> { .init(.clearButton) }
        public var closeButton: Attribute<Element> { .init(.closeButton) }
        public var decrementButton: Attribute<Element> { .init(.decrementButton) }
        public var defaultButton: Attribute<Element> { .init(.defaultButton) }
        public var fullScreenButton: Attribute<Element> { .init(.fullScreenButton) }
        public var growArea: Attribute<Element> { .init(.growArea) }
        public var handles: Attribute<[Element]> { .init(.handles) }
        public var horizontalScrollBar: Attribute<Element> { .init(.horizontalScrollBar) }
        public var incrementButton: Attribute<Element> { .init(.incrementButton) }
        public var incrementor: Attribute<Element> { .init(.init(rawValue: kAXIncrementorAttribute)) }
        public var minimizeButton: Attribute<Element> { .init(.minimizeButton) }
        public var overflowButton: Attribute<Element> { .init(.overflowButton) }
        public var proxy: Attribute<Element> { .init(.proxy) }
        public var searchButton: Attribute<Element> { .init(.searchButton) }
        public var searchMenu: Attribute<Element> { .init(.searchMenu) }
        public var splitters: Attribute<[Element]> { .init(.splitters) }
        public var tabs: Attribute<[Element]> { .init(.tabs) }
        public var toolbarButton: Attribute<Element> { .init(.toolbarButton) }
        public var verticalScrollBar: Attribute<Element> { .init(.verticalScrollBar) }
        public var zoomButton: Attribute<Element> { .init(.zoomButton) }

        // --- [DATE_AND_TIME_FIELDS]

        public var ampmField: Attribute<Element> { .init(.init(rawValue: kAXAMPMFieldAttribute)) }
        public var dayField: Attribute<Element> { .init(.init(rawValue: kAXDayFieldAttribute)) }
        public var hourField: Attribute<Element> { .init(.init(rawValue: kAXHourFieldAttribute)) }
        public var minuteField: Attribute<Element> { .init(.init(rawValue: kAXMinuteFieldAttribute)) }
        public var monthField: Attribute<Element> { .init(.init(rawValue: kAXMonthFieldAttribute)) }
        public var secondField: Attribute<Element> { .init(.init(rawValue: kAXSecondFieldAttribute)) }
        public var yearField: Attribute<Element> { .init(.init(rawValue: kAXYearFieldAttribute)) }

        // --- [MEASUREMENT]

        public var horizontalUnitDescription: Attribute<String> { .init(.horizontalUnitDescription) }
        public var horizontalUnits: Attribute<NSAccessibility.RulerUnitValue> { .init(.horizontalUnits) }
        public var markerGroupUIElement: Attribute<Element> { .init(.markerGroupUIElement) }
        public var markerType: Attribute<NSAccessibility.RulerMarkerTypeValue> { .init(.markerType) }
        public var markerTypeDescription: Attribute<String> { .init(.markerTypeDescription) }
        public var markerUIElements: Attribute<[Element]> { .init(.markerUIElements) }
        public var markerValues: Attribute<[Double]> { .init(.markerValues) }
        public var unitDescription: Attribute<String> { .init(.unitDescription) }
        public var units: Attribute<NSAccessibility.RulerUnitValue> { .init(.units) }
        public var verticalUnitDescription: Attribute<String> { .init(.verticalUnitDescription) }
        public var verticalUnits: Attribute<NSAccessibility.RulerUnitValue> { .init(.verticalUnits) }

        // --- [MENUS]

        public var extrasMenuBar: Attribute<Element> { .init(.extrasMenuBar) }
        public var menuBar: Attribute<Element> { .init(.menuBar) }
        public var menuItemCmdChar: Attribute<String> { .init(.menuItemCmdChar) }
        public var menuItemCmdGlyph: Attribute<CGGlyph> { .init(.menuItemCmdGlyph) }
        public var menuItemCmdModifiers: Attribute<AXMenuItemModifiers> { .init(.menuItemCmdModifiers) }
        public var menuItemCmdVirtualKey: Attribute<CGKeyCode> { .init(.menuItemCmdVirtualKey) }
        public var menuItemMarkChar: Attribute<String> { .init(.menuItemMarkChar) }
        public var menuItemPrimaryUIElement: Attribute<Element> { .init(.menuItemPrimaryUIElement) }
        public var shownMenuUIElement: Attribute<Element> { .init(.init(rawValue: kAXShownMenuUIElementAttribute)) }
        public var shownMenu: Attribute<Element> { .init(.shownMenu) }

        // --- [TABLES_AND_OUTLINES]

        public var columnCount: Attribute<Int> { .init(.columnCount, .index) }
        public var columnHeaderUIElements: Attribute<[Element]> { .init(.columnHeaderUIElements) }
        public var columnIndexRange: Attribute<Range<Int>> { .init(.columnIndexRange) }
        public var columns: Attribute<[Element]> { .init(.columns) }
        public var columnTitles: Attribute<[Element]> { .init(.columnTitles) }
        public var disclosedByRow: Attribute<Element> { .init(.disclosedByRow) }
        public var disclosedRows: Attribute<[Element]> { .init(.disclosedRows) }
        public var disclosing: Attribute<Bool> { .init(.disclosing) }
        public var disclosureLevel: Attribute<Int> { .init(.disclosureLevel, .index) }
        public var header: Attribute<Element> { .init(.header) }
        public var index: Attribute<Int> { .init(.index, .index) }
        public var orderedByRow: Attribute<Bool> { .init(.orderedByRow) }
        public var rowCount: Attribute<Int> { .init(.rowCount, .index) }
        public var rowHeaderUIElements: Attribute<[Element]> { .init(.rowHeaderUIElements) }
        public var rowIndexRange: Attribute<Range<Int>> { .init(.rowIndexRange) }
        public var rows: Attribute<[Element]> { .init(.rows) }
        public var selectedCells: Attribute<[Element]> { .init(.selectedCells, requiresPeer: true) }
        public var selectedColumns: Attribute<[Element]> { .init(.selectedColumns, requiresPeer: true) }
        public var selectedRows: Attribute<[Element]> { .init(.selectedRows, requiresPeer: true) }
        public var visibleCells: Attribute<[Element]> { .init(.visibleCells) }
        public var visibleColumns: Attribute<[Element]> { .init(.visibleColumns) }
        public var visibleRows: Attribute<[Element]> { .init(.visibleRows) }

        // --- [WEB_CONTENT]

        public var accessKey: Attribute<String> { .init(.init(rawValue: kAXAccessKeyAttribute)) }
        public var activeElement: Attribute<Element> { .init(.init(rawValue: kAXActiveElementAttribute)) }
        public var ariaAtomic: Attribute<Bool> { .init(.init(rawValue: kAXARIAAtomicAttribute)) }
        public var ariaColumnCount: Attribute<Int> { .init(.init(rawValue: kAXARIAColumnCountAttribute)) }
        public var ariaColumnIndex: Attribute<Int> { .init(.init(rawValue: kAXARIAColumnIndexAttribute), .index) }
        public var ariaCurrent: Attribute<OpenEnum<CurrentItem>> { .init(.ariaCurrent) }
        public var ariaLive: Attribute<OpenEnum<LiveRegion>> { .init(.init(rawValue: kAXARIALiveAttribute)) }
        public var ariaPosInSet: Attribute<Int> { .init(.ariaPosInSet, .index) }
        public var ariaRelevant: Attribute<[OpenEnum<RelevantChange>]> {
            .init(
                .init(rawValue: kAXARIARelevantAttribute),
                .init(
                    { $0[case: \.text]?.split(whereSeparator: \.isWhitespace).map { OpenEnum(rawValue: String($0)) } },
                    encoding: { changes in .text(value: changes.map(\.rawValue).joined(separator: " ")) }))
        }
        public var ariaRowCount: Attribute<Int> { .init(.ariaRowCount) }
        public var ariaRowIndex: Attribute<Int> { .init(.init(rawValue: kAXARIARowIndexAttribute), .index) }
        public var ariaSetSize: Attribute<Int> { .init(.ariaSetSize) }
        public var autoInteractable: Attribute<Bool> { .init(.autoInteractableAttribute) }
        public var blockQuoteLevel: Attribute<Int> { .init(.blockQuoteLevelAttribute, .index) }
        public var brailleLabel: Attribute<String> { .init(.init(rawValue: kAXBrailleLabelAttribute)) }
        public var brailleRoleDescription: Attribute<String> { .init(.init(rawValue: kAXBrailleRoleDescriptionAttribute)) }
        public var caretBrowsingEnabled: Attribute<Bool> { .init(.init(rawValue: kAXCaretBrowsingEnabledAttribute)) }
        public var dateTimeComponents: Attribute<DateTimeComponents> { .init(.dateTimeComponentsAttribute) }
        public var dateTimeValue: Attribute<String> { .init(.init(rawValue: kAXDatetimeValueAttribute)) }
        public var describedBy: Attribute<[Element]> { .init(.init(rawValue: kAXDescribedByAttribute)) }
        public var domClassList: Attribute<[String]> { .init(.init(rawValue: kAXDOMClassListAttribute)) }
        public var domIdentifier: Attribute<String> { .init(.domIdentifier) }
        public var dropEffects: Attribute<[String]> { .init(.init(rawValue: kAXDropEffectsAttribute)) }
        public var editableAncestor: Attribute<Element> { .init(.editableAncestor) }
        public var errorMessageElements: Attribute<[Element]> { .init(.init(rawValue: kAXErrorMessageElementsAttribute)) }
        public var expandedTextValue: Attribute<String> { .init(.init(rawValue: kAXExpandedTextValueAttribute)) }
        public var focusableAncestor: Attribute<Element> { .init(.init(rawValue: kAXFocusableAncestorAttribute)) }
        public var grabbed: Attribute<Bool> { .init(.init(rawValue: kAXGrabbedAttribute)) }
        public var hasDocumentRoleAncestor: Attribute<Bool> { .init(.init(rawValue: kAXHasDocumentRoleAncestorAttribute)) }
        public var hasPopup: Attribute<Bool> { .init(.hasPopup) }
        public var hasWebApplicationAncestor: Attribute<Bool> { .init(.init(rawValue: kAXHasWebApplicationAncestorAttribute)) }
        public var headingLevel: Attribute<Int> { .init(.headingLevelAttribute, .index) }
        public var highestEditableAncestor: Attribute<Element> { .init(.init(rawValue: kAXHighestEditableAncestorAttribute)) }
        public var inlineText: Attribute<Bool> { .init(.init(rawValue: kAXInlineTextAttribute)) }
        public var intersectionWithSelectionRange: Attribute<Range<Int>> { .init(.intersectionWithSelectionRange) }
        public var invalid: Attribute<OpenEnum<InvalidState>> { .init(.invalid) }
        public var keyShortcuts: Attribute<String> { .init(.init(rawValue: kAXKeyShortcutsAttribute)) }
        public var linkUIElements: Attribute<[Element]> { .init(.init(rawValue: kAXLinkUIElementsAttribute)) }
        public var loaded: Attribute<Bool> { .init(.loaded) }
        public var loadingProgress: Attribute<Double> { .init(.loadingProgress) }
        public var owns: Attribute<[Element]> { .init(.init(rawValue: kAXOwnsAttribute)) }
        public var popupValue: Attribute<OpenEnum<Popup>> { .init(.popupValue) }
        public var preventKeyboardDOMEventDispatch: Attribute<Bool> { .init(.init(rawValue: kAXPreventKeyboardDOMEventDispatchAttribute)) }
        public var valueAutofillAvailable: Attribute<Bool> { .init(.init(rawValue: kAXValueAutofillAvailableAttribute)) }
        public var visited: Attribute<Bool> { .init(.visitedAttribute) }

        // --- [MATH]

        public var mathBase: Attribute<Element> { .init(.init(rawValue: kAXMathBaseAttribute)) }
        public var mathFencedClose: Attribute<String> { .init(.init(rawValue: kAXMathFencedCloseAttribute)) }
        public var mathFencedOpen: Attribute<String> { .init(.init(rawValue: kAXMathFencedOpenAttribute)) }
        public var mathFractionDenominator: Attribute<Element> { .init(.init(rawValue: kAXMathFractionDenominatorAttribute)) }
        public var mathFractionNumerator: Attribute<Element> { .init(.init(rawValue: kAXMathFractionNumeratorAttribute)) }
        public var mathLineThickness: Attribute<Int> { .init(.init(rawValue: kAXMathLineThicknessAttribute)) }
        public var mathOver: Attribute<Element> { .init(.init(rawValue: kAXMathOverAttribute)) }
        public var mathPostscripts: Attribute<[[String: AttributeValue<Element>]]> { .init(.init(rawValue: kAXMathPostscriptsAttribute)) }
        public var mathPrescripts: Attribute<[[String: AttributeValue<Element>]]> { .init(.init(rawValue: kAXMathPrescriptsAttribute)) }
        public var mathRootIndex: Attribute<Element> { .init(.init(rawValue: kAXMathRootIndexAttribute)) }
        public var mathRootRadicand: Attribute<[Element]> { .init(.init(rawValue: kAXMathRootRadicandAttribute)) }
        public var mathSubscript: Attribute<Element> { .init(.init(rawValue: kAXMathSubscriptAttribute)) }
        public var mathSuperscript: Attribute<Element> { .init(.init(rawValue: kAXMathSuperscriptAttribute)) }
        public var mathUnder: Attribute<Element> { .init(.init(rawValue: kAXMathUnderAttribute)) }
    }

    static let names = Names()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element.DateTimeComponents: AttributeCodable {}
