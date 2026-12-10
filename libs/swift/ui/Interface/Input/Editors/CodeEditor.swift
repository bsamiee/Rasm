internal import Algorithms
internal import AppKit
internal import Appearance
public import Foundation
public import Interaction
internal import Motion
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
        if isParked {
            needsRestyle = true
            return false
        }
        return true
    }

    public mutating func requestGutterRefresh() -> Bool {
        if isParked {
            needsGutterRefresh = true
            return false
        }
        return true
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
private final class CodeLineGutterView: NSView {
    // --- [STATE]

    var textView: NSTextView?
    var lineIndex = CodeLineIndex()
    var resolvedTheme: ResolvedSyntaxTheme?
    var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
    var activeLineIndex = 0
    var diffMarkers: [Int: CodeDiffMarker] = [:]
    var scrollOffsetY: CGFloat = 0 {
        didSet {
            if abs(scrollOffsetY - oldValue) > 0.25 {
                needsDisplay = true
            }
        }
    }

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

        let insetTop = textView.textContainerOrigin.y
        let visibleMinY = scrollOffsetY - 40
        let visibleMaxY = scrollOffsetY + bounds.height + 40
        let numberColor = NSColor(cgColor: theme[.lineNumber].cgColor) ?? .secondaryLabelColor
        let activeNumberColor = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
        let currentHighlight = NSColor(cgColor: theme[.currentLine].cgColor)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right

        let startLocation = contentManager.documentRange.location
        layoutManager.enumerateTextLayoutFragments(from: startLocation, options: [.ensuresLayout]) { fragment in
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
private final class CodeTextKit2Controller: NSObject, NSTextViewDelegate, NSTextContentStorageDelegate {
    // --- [STATE]

    let scrollView: NativeScrollView
    let textView: NSTextView
    let contentStorage: NSTextContentStorage
    let layoutManager: NSTextLayoutManager
    let textContainer: NSTextContainer
    let gutterView: CodeLineGutterView

    var onTextChange: (@MainActor (String) -> Void)?
    var onSelectionChange: (@MainActor (NSRange, CodeLinePosition) -> Void)?

    private var lineIndex = CodeLineIndex()
    private var parking = EditorParkingState()
    private var currentSnapshot: CodeSyntaxSnapshot?
    private var findMatches: [FindMatch] = []
    private var activeFindMatchIndex: Int?
    private var resolvedTheme: ResolvedSyntaxTheme?
    private var scrollerPalette: ScrollerPalette?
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
        textView = NSTextView(frame: .zero, textContainer: textContainer)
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
        contentStorage.delegate = self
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
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width]

        gutterView.textView = textView
        scrollView.documentView = textView
        scrollView.leadingAccessoryView = gutterView
        scrollView.insetClipView.postsBoundsChangedNotifications = true

        fallbackObserver = NotificationCenter.default.addObserver(
            forName: NSTextView.willSwitchToNSLayoutManagerNotification,
            object: textView,
            queue: nil,
        ) { _ in
            preconditionFailure("CodeEditor must remain on TextKit 2; TextKit 1 fallback is forbidden.")
        }

        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.insetClipView,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.gutterView.scrollOffsetY = self.scrollView.insetClipView.bounds.origin.y
                if self.parking.requestGutterRefresh() {
                    self.gutterView.needsDisplay = true
                }
            }
        }

        layoutManager.renderingAttributesValidator = { [weak self] layoutManager, layoutFragment in
            MainActor.assumeIsolated {
                self?.validateRenderingAttributes(layoutManager: layoutManager, layoutFragment: layoutFragment)
            }
        }
    }

    // --- [WRITING_TOOLS_GUARD]

    private var isWritingToolsActive: Bool {
        guard let coordinator = textView.writingToolsCoordinator else { return false }
        return coordinator.state != .inactive
    }

    // --- [SYNC]

    func sync(
        text: String,
        snapshot: CodeSyntaxSnapshot?,
        configuration: CodeEditorConfiguration,
        resolvedTheme: ResolvedSyntaxTheme,
        scrollerPalette: ScrollerPalette,
        diffMarkers: [Int: CodeDiffMarker],
        findMatches: [FindMatch],
        activeFindMatchIndex: Int?,
        isParked: Bool,
        scrollToken: ScrollToken?,
    ) {
        let parkingFlush = parking.setParked(isParked)
        let themeChanged = self.resolvedTheme != resolvedTheme || self.scrollerPalette != scrollerPalette
        let configChanged = self.configuration != configuration
        let snapshotChanged = currentSnapshot != snapshot
        let findChanged = self.findMatches != findMatches || self.activeFindMatchIndex != activeFindMatchIndex

        self.configuration = configuration
        self.resolvedTheme = resolvedTheme
        self.scrollerPalette = scrollerPalette
        self.findMatches = findMatches
        self.activeFindMatchIndex = activeFindMatchIndex
        currentSnapshot = snapshot
        gutterView.resolvedTheme = resolvedTheme
        gutterView.diffMarkers = diffMarkers

        scrollView.attachToken(scrollToken)
        if configChanged || themeChanged {
            applyConfigurationAndTheme()
        }

        if !isWritingToolsActive, !text.utf16.elementsEqual(textView.string.utf16) {
            applyBulkDetachedReplacement(text)
        }

        if snapshotChanged || themeChanged || findChanged || parkingFlush.flushRestyle {
            invalidateVisibleSyntax()
        }
        if parkingFlush.flushGutter || themeChanged || configChanged {
            gutterView.needsDisplay = true
        }
    }

    private func applyConfigurationAndTheme() {
        guard let theme = resolvedTheme else { return }
        let codeFont = NSFont.monospacedSystemFont(ofSize: configuration.fontSize, weight: .regular)
        let gutterFont = NSFont.monospacedDigitSystemFont(ofSize: max(10, configuration.fontSize - 1), weight: .regular)
        textView.font = codeFont
        textView.isEditable = configuration.isEditable
        textView.backgroundColor = NSColor(cgColor: theme.canvas.cgColor) ?? .textBackgroundColor
        textView.insertionPointColor = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
        textView.textColor = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
        gutterView.font = gutterFont

        let wraps = configuration.wrapsLines
        textContainer.widthTracksTextView = wraps
        textView.isHorizontallyResizable = !wraps
        textContainer.containerSize = NSSize(
            width: wraps ? max(1, scrollView.insetClipView.bounds.width) : CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude,
        )

        var style = scrollView.style
        style.axes = wraps ? [.vertical] : [.vertical, .horizontal]
        style.floatingAccessories = configuration.showsLineNumbers ? [.leadingGutter] : []
        scrollView.style = style
        scrollView.leadingAccessoryView = configuration.showsLineNumbers ? gutterView : nil
        scrollView.scrollerPalette = scrollerPalette
        gutterView.invalidateIntrinsicContentSize()
    }

    private func applyBulkDetachedReplacement(_ newText: String) {
        guard let theme = resolvedTheme else { return }
        let codeFont = NSFont.monospacedSystemFont(ofSize: configuration.fontSize, weight: .regular)
        let baseColor = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
        let paragraph = NSMutableParagraphStyle()
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: codeFont]).width
        paragraph.defaultTabInterval = max(8, spaceWidth * CGFloat(configuration.tabWidth))
        paragraph.tabStops = []

        let detached = NSMutableAttributedString(
            string: newText,
            attributes: [
                .font: codeFont,
                .foregroundColor: baseColor,
                .paragraphStyle: paragraph,
            ],
        )

        isProgrammaticUpdate = true
        defer { isProgrammaticUpdate = false }
        let previousSelection = textView.selectedRange()
        contentStorage.performEditingTransaction {
            contentStorage.attributedString = detached
        }
        lineIndex = CodeLineIndex(text: newText)
        gutterView.lineIndex = lineIndex
        let clampedLoc = min(previousSelection.location, newText.utf16.count)
        let clampedLen = min(previousSelection.length, newText.utf16.count - clampedLoc)
        textView.setSelectedRange(NSRange(location: clampedLoc, length: clampedLen))
        gutterView.activeLineIndex = lineIndex.lineIndex(atUTF16Offset: clampedLoc)
        scrollView.tile()
    }

    private func invalidateVisibleSyntax() {
        guard !isWritingToolsActive, parking.requestRestyle() else { return }
        let documentRange = contentStorage.documentRange
        layoutManager.invalidateRenderingAttributes(for: documentRange)
        layoutManager.invalidateLayout(for: documentRange)
        gutterView.needsDisplay = true
    }

    private func validateRenderingAttributes(
        layoutManager: NSTextLayoutManager,
        layoutFragment: NSTextLayoutFragment,
    ) {
        guard let theme = resolvedTheme else { return }
        let docStart = contentStorage.documentRange.location
        let fragmentRange = layoutFragment.rangeInElement
        let fragStartOffset = contentStorage.offset(from: docStart, to: fragmentRange.location)
        let fragEndOffset = contentStorage.offset(from: docStart, to: fragmentRange.endLocation)
        guard fragEndOffset > fragStartOffset else { return }

        if let snapshot = currentSnapshot, snapshot.source.utf16.elementsEqual(textView.string.utf16) {
            let startIdx = snapshot.renderingSpans.partitioningIndex { span in span.range.upperBound > fragStartOffset }
            for span in snapshot.renderingSpans[startIdx...] {
                if span.range.location >= fragEndOffset { break }
                let clippedStart = max(span.range.location, fragStartOffset)
                let clippedEnd = min(span.range.upperBound, fragEndOffset)
                guard clippedEnd > clippedStart,
                    let rangeStart = contentStorage.location(docStart, offsetBy: clippedStart),
                    let rangeEnd = contentStorage.location(docStart, offsetBy: clippedEnd),
                    let textRange = NSTextRange(location: rangeStart, end: rangeEnd),
                    let color = NSColor(cgColor: theme[span.role].cgColor)
                else { continue }
                layoutManager.addRenderingAttribute(.foregroundColor, value: color, for: textRange)
            }
        }

        for (index, match) in findMatches.enumerated() {
            guard match.range.upperBound > fragStartOffset, match.range.location < fragEndOffset else { continue }
            let clippedStart = max(match.range.location, fragStartOffset)
            let clippedEnd = min(match.range.upperBound, fragEndOffset)
            guard clippedEnd > clippedStart,
                let rangeStart = contentStorage.location(docStart, offsetBy: clippedStart),
                let rangeEnd = contentStorage.location(docStart, offsetBy: clippedEnd),
                let textRange = NSTextRange(location: rangeStart, end: rangeEnd)
            else { continue }
            let mark: SyntaxHighlight = activeFindMatchIndex == index ? .activeFindMatch : .findMatch
            if let bg = NSColor(cgColor: theme[mark].cgColor) {
                layoutManager.addRenderingAttribute(.backgroundColor, value: bg, for: textRange)
            }
        }
    }

    // --- [DELEGATE]

    func textDidChange(_: Notification) {
        guard !isProgrammaticUpdate else { return }
        let updated = textView.string
        lineIndex = CodeLineIndex(text: updated)
        gutterView.lineIndex = lineIndex
        gutterView.activeLineIndex = lineIndex.lineIndex(atUTF16Offset: textView.selectedRange().location)
        if parking.requestGutterRefresh() {
            gutterView.needsDisplay = true
        }
        onTextChange?(updated)
    }

    func textViewDidChangeSelection(_: Notification) {
        let range = textView.selectedRange()
        let pos = lineIndex.position(atUTF16Offset: range.location)
        if gutterView.activeLineIndex != pos.line {
            gutterView.activeLineIndex = pos.line
            if parking.requestGutterRefresh() {
                gutterView.needsDisplay = true
            }
        }
        onSelectionChange?(range, pos)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct CodeEditor: View {
    @Binding private var text: String
    private let syntaxSnapshot: CodeSyntaxSnapshot?
    private let configuration: CodeEditorConfiguration
    private let diffMarkers: [Int: CodeDiffMarker]
    private let findMatches: [FindMatch]
    private let activeFindMatchIndex: Int?
    private let scrollToken: ScrollToken?
    private let onSelectionChange: (@MainActor (NSRange, CodeLinePosition) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.syntaxTheme) private var syntaxTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.windowState) private var windowState

    public init(
        text: Binding<String>,
        syntaxSnapshot: CodeSyntaxSnapshot? = nil,
        configuration: CodeEditorConfiguration = CodeEditorConfiguration(),
        diffMarkers: [Int: CodeDiffMarker] = [:],
        findMatches: [FindMatch] = [],
        activeFindMatchIndex: Int? = nil,
        scrollToken: ScrollToken? = nil,
        onSelectionChange: (@MainActor (NSRange, CodeLinePosition) -> Void)? = nil,
    ) {
        _text = text
        self.syntaxSnapshot = syntaxSnapshot
        self.configuration = configuration
        self.diffMarkers = diffMarkers
        self.findMatches = findMatches
        self.activeFindMatchIndex = activeFindMatchIndex
        self.scrollToken = scrollToken
        self.onSelectionChange = onSelectionChange
    }

    public var body: some View {
        let resolved = syntaxTheme.resolved(palette: theme.colors, colorScheme: colorScheme, contrast: contrast)
        let scrollerPalette = ScrollerPalette(theme: theme, colorScheme: colorScheme, contrast: contrast)
        let isParked = renderActivity == .paused || windowState.isOccluded

        CodeEditorRepresentable(
            text: $text,
            syntaxSnapshot: syntaxSnapshot,
            configuration: configuration,
            resolvedTheme: resolved,
            scrollerPalette: scrollerPalette,
            diffMarkers: diffMarkers,
            findMatches: findMatches,
            activeFindMatchIndex: activeFindMatchIndex,
            isParked: isParked,
            scrollToken: scrollToken,
            onSelectionChange: onSelectionChange,
        )
        .accessibilityLabel(Text("Code Editor", bundle: .module))
    }
}

private struct CodeEditorRepresentable: NSViewRepresentable {
    @Binding var text: String
    let syntaxSnapshot: CodeSyntaxSnapshot?
    let configuration: CodeEditorConfiguration
    let resolvedTheme: ResolvedSyntaxTheme
    let scrollerPalette: ScrollerPalette
    let diffMarkers: [Int: CodeDiffMarker]
    let findMatches: [FindMatch]
    let activeFindMatchIndex: Int?
    let isParked: Bool
    let scrollToken: ScrollToken?
    let onSelectionChange: (@MainActor (NSRange, CodeLinePosition) -> Void)?

    func makeCoordinator() -> CodeTextKit2Controller {
        CodeTextKit2Controller()
    }

    func makeNSView(context: Context) -> NativeScrollView {
        sync(controller: context.coordinator)
        return context.coordinator.scrollView
    }

    func updateNSView(_: NativeScrollView, context: Context) {
        sync(controller: context.coordinator)
    }

    private func sync(controller: CodeTextKit2Controller) {
        controller.onTextChange = { updated in
            if text != updated { text = updated }
        }
        controller.onSelectionChange = onSelectionChange
        controller.sync(
            text: text,
            snapshot: syntaxSnapshot,
            configuration: configuration,
            resolvedTheme: resolvedTheme,
            scrollerPalette: scrollerPalette,
            diffMarkers: diffMarkers,
            findMatches: findMatches,
            activeFindMatchIndex: activeFindMatchIndex,
            isParked: isParked,
            scrollToken: scrollToken,
        )
    }

    static func dismantleNSView(_: NativeScrollView, coordinator: CodeTextKit2Controller) {
        coordinator.onTextChange = nil
        coordinator.onSelectionChange = nil
    }
}
