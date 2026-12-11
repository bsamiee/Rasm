internal import Algorithms
internal import AppKit
internal import Appearance
internal import Color
public import Foundation
public import Interaction
internal import Motion
internal import os
public import SwiftUI
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum CodeDiffMarker: Hashable, CaseIterable, Sendable {
    case addition
    case removal
    case modification

    public var highlight: SyntaxHighlight {
        switch self {
            case .addition: .addition
            case .removal: .removal
            case .modification: .modification
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CodeEditorConfiguration: Equatable, Hashable, Sendable {
    public var showsLineNumbers: Bool
    public var wrapsLines: Bool
    public var highlightsCurrentLine: Bool
    public var isEditable: Bool
    public var tabWidth: Int
    public var fontSize: CGFloat

    public init(
        showsLineNumbers: Bool = true,
        wrapsLines: Bool = false,
        highlightsCurrentLine: Bool = true,
        isEditable: Bool = true,
        tabWidth: Int = 4,
        fontSize: CGFloat = 13,
    ) {
        self.showsLineNumbers = showsLineNumbers
        self.wrapsLines = wrapsLines
        self.highlightsCurrentLine = highlightsCurrentLine
        self.isEditable = isEditable
        self.tabWidth = max(1, tabWidth)
        self.fontSize = fontSize.isFinite ? max(8, fontSize) : 13
    }
}

public struct EditorParkingState: Equatable, Sendable {
    public private(set) var isParked: Bool = false
    public private(set) var needsRestyle: Bool = false
    public private(set) var needsGutterRefresh: Bool = false

    public init() {}

    public mutating func setParked(_ parked: Bool) -> (flushRestyle: Bool, flushGutter: Bool) {
        isParked = parked
        guard !parked else { return (false, false) }
        let flush = (needsRestyle, needsGutterRefresh)
        needsRestyle = false
        needsGutterRefresh = false
        return flush
    }

    public mutating func requestRestyle() -> Bool {
        needsRestyle = needsRestyle || isParked
        return !isParked
    }

    public mutating func requestGutterRefresh() -> Bool {
        needsGutterRefresh = needsGutterRefresh || isParked
        return !isParked
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
private final class CodeLineGutterView: NSView {
    // --- [STATE]

    weak var textView: NSTextView?
    var lineIndex = CodeLineIndex()
    var resolvedTheme: ResolvedSyntaxTheme?
    var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
    var activeLineIndex: Int? = 0
    var diffMarkers: [Int: CodeDiffMarker] = [:]

    override var isFlipped: Bool { true }

    override var fittingSize: NSSize {
        let digits = max(2, String(max(1, lineIndex.lineCount)).count)
        let digitWidth = ceil(("8" as NSString).size(withAttributes: [.font: font]).width)
        let width = max(38, CGFloat(digits) * digitWidth + 20)
        return NSSize(width: width, height: NSView.noIntrinsicMetric)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    // --- [DRAWING]

    override func draw(_ dirtyRect: NSRect) {
        guard let theme = resolvedTheme else { return }
        if let background = NSColor(cgColor: theme.gutterBackground.cgColor) {
            background.setFill()
            dirtyRect.fill()
        }
        if let divider = NSColor(cgColor: theme.gutterDivider.cgColor) {
            divider.setFill()
            NSRect(x: bounds.maxX - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()
        }

        guard let textView,
            let layoutManager = textView.textLayoutManager,
            let contentManager = layoutManager.textContentManager
        else { return }

        let scrollOffsetY = textView.enclosingScrollView?.contentView.bounds.minY ?? 0
        let insetTop = textView.textContainerOrigin.y
        let visibleMinY = scrollOffsetY - 40
        let visibleMaxY = scrollOffsetY + bounds.height + 40
        let numberColor = NSColor(cgColor: theme[.lineNumber].cgColor) ?? .secondaryLabelColor
        let activeNumberColor = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
        let currentHighlight = NSColor(cgColor: theme[.currentLine].cgColor)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right

        let startLocation =
            layoutManager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, visibleMinY - insetTop)))?.rangeInElement.location
            ?? layoutManager.textViewportLayoutController.viewportRange?.location
        guard let startLocation else { return }
        layoutManager.enumerateTextLayoutFragments(from: startLocation, options: [.ensuresExtraLineFragment]) { fragment in
            let frame = fragment.layoutFragmentFrame
            let minY = frame.minY + insetTop
            if minY > visibleMaxY { return false }
            if frame.maxY + insetTop < visibleMinY { return true }

            let location = fragment.rangeInElement.location
            let utf16Offset = contentManager.offset(from: contentManager.documentRange.location, to: location)
            let line = lineIndex.lineIndex(atUTF16Offset: utf16Offset)
            let yInGutter = minY - scrollOffsetY

            if line == activeLineIndex, let currentHighlight {
                currentHighlight.setFill()
                NSRect(x: 0, y: yInGutter, width: bounds.width - 1, height: frame.height).fill()
            }

            if let marker = diffMarkers[line], let markerColor = NSColor(cgColor: theme[marker.highlight].cgColor) {
                markerColor.setFill()
                NSRect(x: bounds.width - 4, y: yInGutter + 1, width: 3, height: max(2, frame.height - 2)).fill()
            }

            let label = "\(line + 1)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: line == activeLineIndex ? activeNumberColor : numberColor,
                .paragraphStyle: paragraph,
            ]
            let drawRect = NSRect(x: 4, y: yInGutter, width: bounds.width - 12, height: frame.height)
            label.draw(in: drawRect, withAttributes: attributes)
            return true
        }
    }
}

@MainActor
private final class CodeTextView: NSTextView {
    // --- [STATE]

    var onFragmentLayout: (@MainActor (NSTextRange) -> Void)?
    var onViewportLayout: (@MainActor () -> Void)?
    var currentLineColor: NSColor?

    // --- [DRAWING]

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let currentLineColor,
            selectedRange().location != NSNotFound,
            let layoutManager = textLayoutManager,
            let content = layoutManager.textContentManager,
            let location = content.location(content.documentRange.location, offsetBy: selectedRange().location),
            let frame = layoutManager.textLayoutFragment(for: location)?.layoutFragmentFrame
        else { return }
        currentLineColor.setFill()
        NSRect(x: rect.minX, y: frame.minY + textContainerOrigin.y, width: rect.width, height: frame.height).intersection(rect).fill()
    }

    // --- [VIEWPORT]

    override func textViewportLayoutController(
        _ controller: NSTextViewportLayoutController,
        configureRenderingSurfaceFor fragment: NSTextLayoutFragment,
    ) {
        onFragmentLayout?(fragment.rangeInElement)
        super.textViewportLayoutController(controller, configureRenderingSurfaceFor: fragment)
    }

    override func textViewportLayoutControllerDidLayout(_ controller: NSTextViewportLayoutController) {
        super.textViewportLayoutControllerDidLayout(controller)
        onViewportLayout?()
    }
}

@MainActor
private final class CodeTextKit2Controller: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate {
    // --- [STATE]

    let scrollView: NativeScrollView
    let textView: CodeTextView
    let contentStorage: NSTextContentStorage
    let layoutManager: NSTextLayoutManager
    let textContainer: NSTextContainer
    let gutterView: CodeLineGutterView

    var onTextChange: (@MainActor (String) -> Void)?
    var onSelectionChange: (@MainActor (NSRange, CodeLinePosition) -> Void)?

    private var parking = EditorParkingState()
    private var currentSnapshot: CodeSyntaxSnapshot?
    private var snapshotMatchesText = false
    private var pendingRendering = RangeSet<Int>()
    private var findMatches: [FindMatch] = []
    private var indexedMatches: [(range: NSRange, index: Int, prefixEnd: Int)] = []
    private var themeInputs: (SyntaxTheme, Palette, ColorScheme, ColorSchemeContrast)?
    private var lastText = ""
    private var gutterWidth: CGFloat = 0
    private var activeFindMatchIndex: Int?
    private var configuration = CodeEditorConfiguration()
    private var isProgrammaticUpdate = false
    private var fallbackObserver: (any NSObjectProtocol)?
    private var clipBoundsObserver: (any NSObjectProtocol)?

    // --- [LIFECYCLE]

    override init() {
        contentStorage = NSTextContentStorage()
        layoutManager = NSTextLayoutManager()
        textContainer = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        contentStorage.addTextLayoutManager(layoutManager)
        layoutManager.textContainer = textContainer
        textView = CodeTextView(frame: .zero, textContainer: textContainer)
        gutterView = CodeLineGutterView(frame: .zero)
        scrollView = NativeScrollView(
            style: ScrollViewportStyle(
                scrollerChrome: .overlayNoSlot,
                axes: [.vertical, .horizontal],
                floatingAccessories: [.leadingGutter],
            )
        )
        super.init()
        configureTextKit2()
    }

    isolated deinit {
        if let fallbackObserver { NotificationCenter.default.removeObserver(fallbackObserver) }
        if let clipBoundsObserver { NotificationCenter.default.removeObserver(clipBoundsObserver) }
    }

    private func configureTextKit2() {
        contentStorage.textStorage?.delegate = self
        textView.delegate = self
        textView.allowsUndo = true
        textView.usesFindBar = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = true
        textView.usesAdaptiveColorMappingForDarkAppearance = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textContainer.widthTracksTextView = false
        textView.autoresizingMask = []

        gutterView.textView = textView
        scrollView.documentView = textView
        scrollView.leadingAccessoryView = gutterView
        scrollView.insetClipView.postsBoundsChangedNotifications = true

        fallbackObserver = NotificationCenter.default.addObserver(
            forName: NSTextView.willSwitchToNSLayoutManagerNotification,
            object: textView,
            queue: nil,
        ) { _ in
            Logger(subsystem: "Interface", category: "CodeEditor").error("NSTextView switched to TextKit 1")
        }

        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.insetClipView,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.syncContainerWidth()
                if self.parking.requestGutterRefresh() {
                    self.gutterView.needsDisplay = true
                }
            }
        }

        textView.onFragmentLayout = { [weak self] range in
            self?.invalidatePendingRendering(in: range)
        }
        textView.onViewportLayout = { [weak self] in self?.refreshGutter() }

        layoutManager.renderingAttributesValidator = { [weak self] _, layoutFragment in
            MainActor.assumeIsolated {
                self?.validateRenderingAttributes(layoutFragment)
            }
        }
    }

    // --- [WRITING_TOOLS_GUARD]

    private var isWritingToolsActive: Bool {
        textView.writingToolsCoordinator.map { coordinator in coordinator.state != .inactive } ?? false
    }

    private var activeLine: Int? {
        let selection = textView.selectedRange()
        return configuration.highlightsCurrentLine && selection.location != NSNotFound
            ? gutterView.lineIndex.lineIndex(atUTF16Offset: selection.location) : nil
    }

    // --- [SYNC]

    func sync(_ editor: CodeEditorRepresentable) {
        onTextChange = { updated in
            if !editor.text.utf16.elementsEqual(updated.utf16) { editor.text = updated }
        }
        onSelectionChange = editor.onSelectionChange
        var configuration = editor.configuration
        configuration.isEditable = configuration.isEditable && editor.isEnabled
        let parkingFlush = parking.setParked(editor.renderActivity == .paused || editor.windowState.isOccluded)
        let inputs = (editor.syntaxTheme, editor.theme.colors, editor.colorScheme, editor.contrast)
        let initial = themeInputs == nil
        let themeChanged = themeInputs.map { $0 != inputs } ?? true
        let configChanged = self.configuration != configuration
        let typographyChanged = self.configuration.fontSize != configuration.fontSize || self.configuration.tabWidth != configuration.tabWidth
        let snapshotChanged = currentSnapshot != editor.syntaxSnapshot
        let matchesChanged = findMatches != editor.findMatches
        let findChanged = matchesChanged || activeFindMatchIndex != editor.activeFindMatchIndex
        let markersChanged = gutterView.diffMarkers != editor.diffMarkers

        self.configuration = configuration
        let ring: NSFocusRingType = editor.focusModality == .keyboard ? .exterior : .none
        if textView.focusRingType != ring { textView.focusRingType = ring }
        if themeChanged {
            themeInputs = inputs
            gutterView.resolvedTheme = editor.syntaxTheme.resolved(palette: editor.theme.colors, colorScheme: editor.colorScheme, contrast: editor.contrast)
            scrollView.scrollerPalette = ScrollerPalette(theme: editor.theme, colorScheme: editor.colorScheme, contrast: editor.contrast)
        }
        if matchesChanged {
            findMatches = editor.findMatches
            let sorted = findMatches.enumerated().filter { _, match in
                match.range.location >= 0 && match.range.length > 0 && match.range.location <= Int.max - match.range.length
            }.sorted { lhs, rhs in lhs.element.range.location < rhs.element.range.location }
            let ends = sorted.map(\.element.range.upperBound).reductions(0, max).dropFirst()
            indexedMatches = zip(sorted, ends).map { entry, end in (entry.element.range, entry.offset, end) }
        }
        activeFindMatchIndex = editor.activeFindMatchIndex
        currentSnapshot = editor.syntaxSnapshot
        gutterView.diffMarkers = editor.diffMarkers

        scrollView.attachToken(editor.scrollToken)
        let textChanged = !isWritingToolsActive && !editor.text.utf16.elementsEqual(lastText.utf16)
        if configChanged || themeChanged {
            applyConfigurationAndTheme(fontChanged: typographyChanged || initial)
        }

        if textChanged {
            replaceText(editor.text, registerUndo: !initial && configuration.isEditable)
        }
        if snapshotChanged || textChanged {
            snapshotMatchesText = currentSnapshot.map { snapshot in snapshot.utf16Length == gutterView.lineIndex.utf16Length && snapshot.source.utf16.elementsEqual(lastText.utf16) } ?? false
        }
        gutterView.activeLineIndex = activeLine

        if snapshotChanged || themeChanged || findChanged || configChanged || textChanged || parkingFlush.flushRestyle {
            invalidateSyntax()
        }
        if parkingFlush.flushGutter { textView.needsDisplay = true }
        if parkingFlush.flushGutter || themeChanged || configChanged || markersChanged || textChanged {
            refreshGutter()
        }
    }

    private func applyConfigurationAndTheme(fontChanged: Bool) {
        guard let theme = gutterView.resolvedTheme else { return }
        let size = configuration.fontSize.isFinite ? max(8, configuration.fontSize) : 13
        let codeFont = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let gutterFont = NSFont.monospacedDigitSystemFont(ofSize: max(10, size - 1), weight: .regular)
        textView.isEditable = configuration.isEditable
        textView.backgroundColor = NSColor(cgColor: theme.canvas.cgColor) ?? .textBackgroundColor
        textView.currentLineColor = configuration.highlightsCurrentLine ? NSColor(cgColor: theme[.currentLine].cgColor) : nil
        textView.insertionPointColor = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
        let foreground = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
        textView.selectedTextAttributes = [.backgroundColor: NSColor(cgColor: theme[.selection].cgColor) ?? .selectedTextBackgroundColor]
        let paragraph = NSMutableParagraphStyle()
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: codeFont]).width
        paragraph.defaultTabInterval = spaceWidth * CGFloat(max(1, configuration.tabWidth))
        paragraph.tabStops = []
        let typingAttributes: [NSAttributedString.Key: Any] = [.font: codeFont, .foregroundColor: foreground, .paragraphStyle: paragraph]
        if fontChanged || textView.typingAttributes[.font] == nil {
            if let storage = contentStorage.textStorage, storage.length > 0 {
                contentStorage.performEditingTransaction {
                    storage.addAttributes([.font: codeFont, .paragraphStyle: paragraph], range: NSRange(location: 0, length: storage.length))
                }
            }
            textView.defaultParagraphStyle = paragraph
        }
        textView.typingAttributes = typingAttributes
        gutterView.font = gutterFont

        let wraps = configuration.wrapsLines
        if textView.isHorizontallyResizable == wraps { textView.isHorizontallyResizable = !wraps }
        let mask: NSView.AutoresizingMask = wraps ? [.width] : []
        if textView.autoresizingMask != mask { textView.autoresizingMask = mask }
        var style = scrollView.style
        style.axes = wraps ? [.vertical] : [.vertical, .horizontal]
        style.floatingAccessories = configuration.showsLineNumbers ? [.leadingGutter] : []
        if scrollView.style != style { scrollView.style = style }
        if configuration.showsLineNumbers != (scrollView.leadingAccessoryView != nil) {
            scrollView.leadingAccessoryView = configuration.showsLineNumbers ? gutterView : nil
        }
        refreshGutterWidth()
        syncContainerWidth()
    }

    // --- [LAYOUT]

    private func syncContainerWidth() {
        let viewportWidth = scrollView.insetClipView.bounds.width
        let usableWidth = viewportWidth - 2 * textView.textContainerInset.width
        guard !configuration.wrapsLines || usableWidth > 0 else { return }
        let width =
            configuration.wrapsLines
            ? usableWidth
            : CGFloat.greatestFiniteMagnitude
        if configuration.wrapsLines, viewportWidth > 0, textView.frame.width != viewportWidth {
            textView.setFrameSize(NSSize(width: viewportWidth, height: textView.frame.height))
        }
        guard textContainer.containerSize.width != width else { return }
        textContainer.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    }

    // --- [TEXT]

    private func replaceText(_ newText: String, registerUndo: Bool) {
        guard let storage = textView.textLayoutManager == nil ? unsafe textView.textStorage : contentStorage.textStorage else { return }
        isProgrammaticUpdate = true
        defer { isProgrammaticUpdate = false }
        let previousSelection = textView.selectedRange()
        let replacement = NSAttributedString(string: newText, attributes: textView.typingAttributes)
        let range = NSRange(location: 0, length: storage.length)
        if registerUndo {
            guard textView.performValidatedReplacement(in: range, with: replacement) else { return }
        } else {
            if textView.textLayoutManager == nil {
                storage.replaceCharacters(in: range, with: replacement)
            } else {
                contentStorage.performEditingTransaction {
                    storage.replaceCharacters(in: range, with: replacement)
                }
            }
        }
        lastText = textView.string
        if textView.textLayoutManager == nil {
            gutterView.lineIndex = CodeLineIndex(text: lastText)
        }
        let clampedLoc = min(previousSelection.location, storage.length)
        let clampedLen = min(previousSelection.length, storage.length - clampedLoc)
        let selection = NSRange(location: clampedLoc, length: clampedLen)
        textView.setSelectedRange(selection)
        refreshGutterWidth()
    }

    // --- [RENDERING]

    private func invalidateSyntax() {
        pendingRendering = RangeSet(0..<gutterView.lineIndex.utf16Length)
        guard !isWritingToolsActive, parking.requestRestyle(), textView.textLayoutManager != nil else { return }
        if let viewport = layoutManager.textViewportLayoutController.viewportRange {
            invalidatePendingRendering(in: viewport)
        }
        textView.needsDisplay = true
    }

    private func invalidatePendingRendering(in range: NSTextRange) {
        guard !pendingRendering.isEmpty, !isWritingToolsActive, parking.requestRestyle() else { return }
        let start = contentStorage.documentRange.location
        let lower = contentStorage.offset(from: start, to: range.location)
        let upper = contentStorage.offset(from: start, to: range.endLocation)
        guard lower >= 0, upper > lower else { return }
        let visible = lower..<upper
        guard !pendingRendering.isDisjoint(RangeSet(visible)) else { return }
        pendingRendering.remove(contentsOf: visible)
        layoutManager.invalidateRenderingAttributes(for: range)
    }

    private func validateRenderingAttributes(_ layoutFragment: NSTextLayoutFragment) {
        guard let theme = gutterView.resolvedTheme else { return }
        let docStart = contentStorage.documentRange.location
        let fragmentRange = layoutFragment.rangeInElement
        let fragStartOffset = contentStorage.offset(from: docStart, to: fragmentRange.location)
        let fragEndOffset = contentStorage.offset(from: docStart, to: fragmentRange.endLocation)
        guard fragStartOffset >= 0, fragEndOffset > fragStartOffset else { return }
        pendingRendering.remove(contentsOf: fragStartOffset..<fragEndOffset)

        let baseColor = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
        layoutManager.setRenderingAttributes([.foregroundColor: baseColor], for: fragmentRange)
        let fragment = fragStartOffset..<fragEndOffset
        if let snapshot = currentSnapshot, snapshotMatchesText {
            let startIdx = snapshot.renderingSpans.partitioningIndex { span in span.range.upperBound > fragStartOffset }
            for span in snapshot.renderingSpans[startIdx...].prefix(while: { span in span.range.location < fragEndOffset }) {
                applyRenderingColor(theme[span.role], key: .foregroundColor, range: span.range, within: fragment)
            }
        }

        let matchStart = indexedMatches.partitioningIndex { match in match.prefixEnd > fragStartOffset }
        for match in indexedMatches[matchStart...].prefix(while: { match in match.range.location < fragEndOffset }) {
            let mark: SyntaxHighlight = activeFindMatchIndex == match.index ? .activeFindMatch : .findMatch
            applyRenderingColor(theme[mark], key: .backgroundColor, range: match.range, within: fragment)
        }
    }

    private func applyRenderingColor(
        _ color: PerceptualColor,
        key: NSAttributedString.Key,
        range: NSRange,
        within fragment: Range<Int>,
    ) {
        let lower = max(range.location, fragment.lowerBound)
        let upper = min(range.upperBound, fragment.upperBound)
        let docStart = contentStorage.documentRange.location
        guard upper > lower,
            let start = contentStorage.location(docStart, offsetBy: lower),
            let end = contentStorage.location(docStart, offsetBy: upper),
            let textRange = NSTextRange(location: start, end: end),
            let value = NSColor(cgColor: color.cgColor)
        else { return }
        layoutManager.addRenderingAttribute(key, value: value, for: textRange)
    }

    // --- [GUTTER]

    private func refreshGutter() {
        guard parking.requestGutterRefresh() else { return }
        gutterView.needsDisplay = true
    }

    private func refreshGutterWidth() {
        let width = gutterView.fittingSize.width
        guard width != gutterWidth else { return }
        gutterWidth = width
        scrollView.tile()
    }

    // --- [DELEGATE]

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        gutterView.lineIndex.update(text: textStorage.string as NSString, editedRange: editedRange, changeInLength: delta)
        snapshotMatchesText = false
        pendingRendering = RangeSet(0..<gutterView.lineIndex.utf16Length)
    }

    func textDidChange(_: Notification) {
        guard !isProgrammaticUpdate else { return }
        lastText = textView.string
        if textView.textLayoutManager == nil {
            gutterView.lineIndex = CodeLineIndex(text: lastText)
        }
        snapshotMatchesText = currentSnapshot.map { snapshot in snapshot.utf16Length == gutterView.lineIndex.utf16Length && snapshot.source.utf16.elementsEqual(lastText.utf16) } ?? false
        gutterView.activeLineIndex = activeLine
        refreshGutterWidth()
        invalidateSyntax()
        refreshGutter()
        onTextChange?(lastText)
    }

    func textViewDidChangeSelection(_: Notification) {
        guard !isProgrammaticUpdate else { return }
        let range = textView.selectedRange()
        let pos = gutterView.lineIndex.position(atUTF16Offset: range.location)
        let line = activeLine
        if gutterView.activeLineIndex != line {
            gutterView.activeLineIndex = line
            if parking.requestGutterRefresh() {
                textView.needsDisplay = true
                gutterView.needsDisplay = true
            }
        }
        onSelectionChange?(range, pos)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct CodeEditor: View {
    private let title: LocalizedStringResource
    private let editor: CodeEditorRepresentable

    public init(
        _ title: LocalizedStringResource,
        text: Binding<String>,
        syntaxSnapshot: CodeSyntaxSnapshot? = nil,
        configuration: CodeEditorConfiguration = CodeEditorConfiguration(),
        diffMarkers: [Int: CodeDiffMarker] = [:],
        findMatches: [FindMatch] = [],
        activeFindMatchIndex: Int? = nil,
        scrollToken: ScrollToken? = nil,
        onSelectionChange: (@MainActor (NSRange, CodeLinePosition) -> Void)? = nil,
    ) {
        self.title = title
        editor = CodeEditorRepresentable(
            text: text,
            syntaxSnapshot: syntaxSnapshot,
            configuration: configuration,
            diffMarkers: diffMarkers,
            findMatches: findMatches,
            activeFindMatchIndex: activeFindMatchIndex,
            scrollToken: scrollToken,
            onSelectionChange: onSelectionChange,
        )
    }

    public var body: some View {
        editor.accessibilityLabel(Text(title)).trackFocusModality()
    }
}

private struct CodeEditorRepresentable: NSViewRepresentable {
    @Binding var text: String
    let syntaxSnapshot: CodeSyntaxSnapshot?
    let configuration: CodeEditorConfiguration
    let diffMarkers: [Int: CodeDiffMarker]
    let findMatches: [FindMatch]
    let activeFindMatchIndex: Int?
    let scrollToken: ScrollToken?
    let onSelectionChange: (@MainActor (NSRange, CodeLinePosition) -> Void)?

    @Environment(\.theme) var theme
    @Environment(\.syntaxTheme) var syntaxTheme
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.focusModality) var focusModality
    @Environment(\.renderActivity) var renderActivity
    @Environment(\.windowState) var windowState
    @Environment(\.isEnabled) var isEnabled

    func makeCoordinator() -> CodeTextKit2Controller {
        CodeTextKit2Controller()
    }

    func makeNSView(context: Context) -> NativeScrollView {
        context.coordinator.sync(self)
        return context.coordinator.scrollView
    }

    func updateNSView(_: NativeScrollView, context: Context) {
        context.coordinator.sync(self)
    }

    static func dismantleNSView(_: NativeScrollView, coordinator: CodeTextKit2Controller) {
        coordinator.scrollView.attachToken(nil)
        coordinator.onTextChange = nil
        coordinator.onSelectionChange = nil
    }
}
