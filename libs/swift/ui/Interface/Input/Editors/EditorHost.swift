internal import Algorithms
internal import AppKit
internal import Color
public import Foundation
internal import os
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class EditorTextView: NSTextView {
    // --- [STATE]

    var onFragmentLayout: (@MainActor (NSTextRange) -> Void)?
    var onViewportLayout: (@MainActor () -> Void)?
    var currentLineColor: NSColor?
    var onInputBoundary: (@MainActor () -> Void)?
    var onFocusChange: (@MainActor (Bool) -> Void)?
    var onLineCommand: (@MainActor (CodeEditingCommand) -> Bool)?
    var openLink: (@MainActor (Int) -> Bool)?
    weak var documentUndoManager: UndoManager?
    override var undoManager: UndoManager? { documentUndoManager ?? super.undoManager }
    private(set) var isHandlingInput = false

    // --- [DRAWING]

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        let host = unsafe window
        let selection = selectedRange()
        let ink = host?.isKeyWindow == true && host?.firstResponder === self && selection.location != NSNotFound ? currentLineColor : nil
        ink.flatMap { ink in
            textLayoutManager.flatMap { manager in
                manager.textContentManager.flatMap { content in
                    content.location(content.documentRange.location, offsetBy: selection.location).flatMap { location in
                        manager.textLayoutFragment(for: location).map { fragment in (ink, fragment.layoutFragmentFrame) }
                    }
                }
            }
        }.map { color, frame in
            color.setFill()
            NSRect(x: rect.minX, y: frame.minY + textContainerOrigin.y, width: rect.width, height: frame.height).intersection(rect).fill()
        }
    }

    // --- [INPUT]

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        needsDisplay = true
        (accepted ? onFocusChange : nil)?(true)
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        needsDisplay = true
        (accepted ? onFocusChange : nil)?(false)
        return accepted
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        handleInput { super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }
    }

    override func unmarkText() { handleInput { super.unmarkText() } }

    override func insertText(_ string: Any, replacementRange: NSRange) { handleInput { super.insertText(string, replacementRange: replacementRange) } }

    private func handleInput(_ operation: () -> Void) {
        let wasHandlingInput = exchange(&isHandlingInput, with: true)
        operation()
        isHandlingInput = wasHandlingInput
        (wasHandlingInput ? nil : onInputBoundary)?()
    }

    override func mouseDown(with event: NSEvent) {
        let handler = event.modifierFlags.contains(.command) ? openLink : nil
        let opened =
            handler.flatMap { handle in
                textLayoutManager.flatMap { manager in
                    manager.textContentManager.map { content in
                        let origin = textContainerOrigin
                        let cursor = convert(event.locationInWindow, from: nil)
                        let point = CGPoint(x: cursor.x - origin.x, y: cursor.y - origin.y)
                        let start = content.documentRange.location
                        let hits = manager.textSelectionNavigation.textSelections(
                            interactingAt: point, inContainerAt: start, anchors: [], modifiers: [], selecting: false, bounds: visibleRect.offsetBy(dx: -origin.x, dy: -origin.y))
                        return hits.first?.textRanges.first.map { range in handle(content.offset(from: start, to: range.location)) } ?? false
                    }
                }
            } ?? false
        (opened ? nil : event).map { super.mouseDown(with: $0) }
    }

    override func keyDown(with event: NSEvent) {
        switch (event.modifierFlags.intersection(.deviceIndependentFlagsMask), event.specialKey) {
        case ([.command, .control], .upArrow) where onLineCommand?(.moveLinesUp) == true: break
        case ([.command, .control], .downArrow) where onLineCommand?(.moveLinesDown) == true: break
        case ([.command, .control], .leftArrow) where onLineCommand?(.toggleFold) == true: break
        default: super.keyDown(with: event)
        }
    }

    // --- [VIEWPORT]

    override func textViewportLayoutController(_ controller: NSTextViewportLayoutController, configureRenderingSurfaceFor fragment: NSTextLayoutFragment) {
        onFragmentLayout?(fragment.rangeInElement)
        super.textViewportLayoutController(controller, configureRenderingSurfaceFor: fragment)
    }

    override func textViewportLayoutControllerDidLayout(_ controller: NSTextViewportLayoutController) {
        super.textViewportLayoutControllerDidLayout(controller)
        onViewportLayout?()
    }
}

@MainActor final class EditorTextController: NSObject, NSTextViewDelegate, NSTextContentStorageDelegate, @preconcurrency NSTextStorageDelegate {
    // --- [STATE]

    let scrollView: NativeScrollView
    let textView: EditorTextView
    let contentStorage: NSTextContentStorage
    let layoutManager: NSTextLayoutManager
    let textContainer: NSTextContainer
    let gutterView: CodeLineGutterView

    private var editor: EditorHost?
    private var pendingEditor: EditorHost?
    private var mountedRevision: Int?

    private struct HighlightRequest: Equatable {
        let document: UUID
        let revision: Int
        let provider: UUID
    }

    private enum Highlight {
        case code(CodeSyntaxSnapshot)
        case markdown(MarkdownSourceRendering)

        var spans: [CodeSyntaxSpan] {
            switch self {
            case .code(let syntax): syntax.renderingSpans
            case .markdown(let markdown): markdown.syntax?.renderingSpans ?? []
            }
        }
    }

    private var writingToolsActive = false
    private var hasUncommittedText = false
    private var gutterWidth: CGFloat = 0
    private var isProgrammaticUpdate = false
    private var nativeFolds = Set<Range<Int>>()
    private var parking = EditorParkingState()
    private var highlightKey: HighlightRequest?
    private var highlightTask: Task<Void, Never>?
    private var highlight: Highlight?
    private var needsMarkdownLayout = false
    private var pendingRendering = RangeSet<Int>()
    private var pendingRestoration: CGPoint?
    private var configuration = CodeEditorConfiguration()
    private var fontContext: Font.Context?
    private var themeInputs: (SyntaxTheme, Palette, ColorScheme, ColorSchemeContrast)?
    private var lastFindTarget: NSRange?
    private var matchRanges: [NSRange] = []
    private var fallbackObserver: (any NSObjectProtocol)?
    private var clipBoundsObserver: NotificationCenter.ObservationToken?

    private var markdownRuns: [MarkdownSourceRendering.Run] {
        switch highlight {
        case .markdown(let result): result.runs
        case .code, nil: []
        }
    }

    private var documentStorage: NSTextStorage? { textView.textLayoutManager == nil ? unsafe textView.textStorage : contentStorage.textStorage }

    // --- [LIFECYCLE]

    override init() {
        contentStorage = NSTextContentStorage()
        layoutManager = NSTextLayoutManager()
        textContainer = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        contentStorage.addTextLayoutManager(layoutManager)
        layoutManager.textContainer = textContainer
        textView = EditorTextView(frame: .zero, textContainer: textContainer)
        gutterView = CodeLineGutterView(frame: .zero)
        scrollView = NativeScrollView(style: ScrollViewportStyle(scrollerChrome: .overlayNoSlot, axes: [.vertical, .horizontal], floatingAccessories: [.leadingGutter]))
        super.init()
        configureTextKit()
    }

    isolated deinit {
        highlightTask?.cancel()
        fallbackObserver.map(NotificationCenter.default.removeObserver)
    }

    private func configureTextKit() {
        contentStorage.delegate = self
        contentStorage.textStorage?.delegate = self
        textView.delegate = self
        textView.allowsUndo = false
        textView.importsGraphics = false
        textView.drawsBackground = true
        textView.usesAdaptiveColorMappingForDarkAppearance = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textContainer.widthTracksTextView = false
        gutterView.textView = textView
        gutterView.unfold = { [weak controller = self] range in
            controller.map { controller in
                controller.editor.map { mounted in
                    mounted.session.unfold(range)
                    controller.mount(mounted)
                }
            }
        }
        scrollView.documentView = textView
        scrollView.insetClipView.postsBoundsChangedNotifications = true

        fallbackObserver = NotificationCenter.default.addObserver(forName: NSTextView.willSwitchToNSLayoutManagerNotification, object: textView, queue: nil) { _ in
            Logger(subsystem: "Interface", category: "Editor").error("NSTextView switched to TextKit 1")
        }

        clipBoundsObserver = NotificationCenter.default.addObserver(of: scrollView.insetClipView as NSView, for: .boundsDidChange) { [weak self] _ in
            self?.syncContainerWidth()
            self?.refreshGutter()
        }

        textView.onFragmentLayout = { [weak self] range in self?.invalidatePendingRendering(in: range) }
        textView.onViewportLayout = { [weak self] in
            self?.restoreScroll()
            self?.refreshGutter()
        }
        textView.onInputBoundary = { [weak controller = self] in
            controller.map { controller in
                controller.editor?.session.hasActiveInput = controller.isEditingTransaction
                controller.publishNativeEdit()
            }
        }
        textView.onFocusChange = { [weak self] active in
            self?.refreshGutter()
            self?.editor?.onFocusChange?(active)
        }
        textView.onLineCommand = { [weak self] command in self?.perform(command) ?? false }
        textView.openLink = { [weak self] index in
            switch (self?.editor?.mode, self?.markdownRuns.first { run in NSLocationInRange(index, run.range) }?.target) {
            case (.markdown(let configuration), let link?): return configuration.open?(link) ?? NSWorkspace.shared.open(link.url)
            default: return false
            }
        }
        layoutManager.renderingAttributesValidator = { [weak self] _, fragment in MainActor.assumeIsolated { self?.validateRenderingAttributes(fragment) } }
    }

    func detach() {
        pendingEditor = nil
        (textView.hasMarkedText() ? textView : nil)?.unmarkText()
        clearHighlight()
        mountedRevision = nil
        scrollView.attachToken(nil)
        saveScroll()
        editor?.session.hasActiveInput = false
        editor = nil
        gutterView.breakpoints = nil
        textView.setAccessibilityCustomActions(nil)
        textView.documentUndoManager = nil
    }

    // --- [SYNCHRONIZATION]

    private var isEditingTransaction: Bool { textView.isHandlingInput || textView.hasMarkedText() || writingToolsActive }

    func sync(_ requested: EditorHost) { if isEditingTransaction { pendingEditor = requested } else { mount(requested) } }

    private func mount(_ requested: EditorHost) {
        let incoming = requested.document
        let presentation = requested.session.presentation
        let ownerChanged = editor?.session !== requested.session
        let modeChanged = editor?.mode != requested.mode
        let documentChanged = editor?.document !== incoming || mountedRevision != presentation.revision
        let foldChanged = nativeFolds != presentation.position.folds
        var nextConfiguration = requested.configuration
        nextConfiguration.isEditable = nextConfiguration.isEditable && requested.isEnabled
        nextConfiguration.tabWidth = max(1, nextConfiguration.tabWidth)
        nextConfiguration.fontSize = nextConfiguration.fontSize.isFinite ? max(8, nextConfiguration.fontSize) : CodeEditorConfiguration().fontSize
        let configChanged = configuration != nextConfiguration
        let inputs = (requested.syntaxTheme, requested.theme.colors, requested.colorScheme, requested.contrast)
        let themeChanged = themeInputs.map { $0 != inputs } ?? true
        let nextFontContext = requested.fontContext
        let typographyChanged = configChanged || fontContext != nextFontContext || editor?.theme.typography != requested.theme.typography
        let findChanged = editor?.findQuery != requested.findQuery
        let markersChanged = gutterView.diffMarkers != requested.diffMarkers
        let parkingFlush = parking.setParked(requested.renderActivity == .paused || (requested.windowState.windowNumber != 0 && requested.windowState.isOccluded))

        if ownerChanged {
            saveScroll()
            lastFindTarget = nil
        }
        editor = requested
        pendingEditor = nil
        configuration = nextConfiguration
        fontContext = nextFontContext

        textView.documentUndoManager = incoming.undoManager
        textView.focusRingType = requested.focusModality != .pointer ? .exterior : .none
        textView.usesFindBar = requested.findQuery == nil
        textView.setAccessibilityLabel(requested.title.resolved(in: requested.locale))
        gutterView.breakpoints = requested.breakpoints
        gutterView.canToggleBreakpoints = requested.isEnabled
        gutterView.diffMarkers = requested.diffMarkers
        textView.setAccessibilityCustomActions(
            (requested.isEnabled ? requested.breakpoints : nil).map { _ in
                [
                    NSAccessibilityCustomAction(name: String(localized: "Toggle Breakpoint", bundle: .module, locale: requested.locale)) { [weak controller = self] in
                        controller.map { controller in
                            let line = controller.gutterView.lineIndex.lineIndex(atUTF16Offset: controller.textView.selectedRange().location)
                            return controller.gutterView.toggleBreakpoint(atLine: line)
                        } ?? false
                    }
                ]
            })
        if themeChanged {
            themeInputs = inputs
            gutterView.resolvedTheme = requested.syntaxTheme.resolved(palette: requested.theme.colors, colorScheme: requested.colorScheme, contrast: requested.contrast)
            scrollView.scrollerPalette = ScrollerPalette(theme: requested.theme, colorScheme: requested.colorScheme, contrast: requested.contrast)
        }

        if modeChanged || documentChanged || parkingFlush.flushRestyle { requestHighlight(for: incoming, mode: requested.mode) }
        isProgrammaticUpdate = true
        if themeChanged || typographyChanged || ownerChanged || modeChanged || textView.isRichText != incoming.content.isAttributed { applyConfiguration() }
        nativeFolds = presentation.position.folds
        gutterView.folds = presentation.position.folds
        if documentChanged { replaceText(incoming.content) }
        mountedRevision = presentation.revision
        let ranges = presentation.position.selections.map { NSValue(range: $0) }
        if textView.selectedRanges != ranges || textView.selectionAffinity != requested.session.affinity {
            textView.setSelectedRanges(ranges, affinity: requested.session.affinity, stillSelecting: false)
        }
        syncTypingAttributes(presentation.position.typing)
        if foldChanged || typographyChanged || modeChanged || ownerChanged { layoutManager.invalidateLayout(for: contentStorage.documentRange) }

        if documentChanged || ownerChanged || findChanged || parkingFlush.flushRestyle { updateFind() }
        gutterView.activeLineIndex = activeLine
        if documentChanged || findChanged || foldChanged || modeChanged || themeChanged || parkingFlush.flushRestyle { invalidateSyntax() }
        refreshMarkdownLayout()
        if parkingFlush.flushGutter || themeChanged || configChanged || markersChanged || documentChanged || foldChanged || requested.breakpoints != nil {
            textView.needsDisplay = true
            refreshGutter()
        }
        isProgrammaticUpdate = false
        if ownerChanged {
            pendingRestoration = requested.session.scrollOrigin
            scrollView.layoutSubtreeIfNeeded()
        }
        restoreScroll()
        scrollView.attachToken(requested.scrollToken)
    }

    private func applyConfiguration() {
        gutterView.resolvedTheme.map { theme in
            let sourceTypographicRules = editor?.mode.usesSourceTypography == true
            let bodyFont = editor.flatMap { editor in fontContext.map { editor.theme.typography.body.resolve(in: $0).ctFont as NSFont } }
            let codeFont = NSFont.monospacedSystemFont(ofSize: configuration.fontSize, weight: .regular)
            let font = sourceTypographicRules ? codeFont : bodyFont ?? .systemFont(ofSize: NSFont.systemFontSize)
            textView.isEditable = configuration.isEditable
            let isAttributed = editor?.document.content.isAttributed == true
            textView.isRichText = isAttributed
            textView.isAutomaticQuoteSubstitutionEnabled = isAttributed
            textView.isAutomaticDashSubstitutionEnabled = isAttributed
            textView.isAutomaticTextReplacementEnabled = isAttributed
            textView.isAutomaticSpellingCorrectionEnabled = isAttributed
            textView.backgroundColor = NSColor(cgColor: theme.canvas.cgColor) ?? .textBackgroundColor
            textView.currentLineColor = configuration.highlightsCurrentLine ? NSColor(cgColor: theme[.currentLine].cgColor) : nil
            let foreground = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
            textView.insertionPointColor = foreground
            textView.selectedTextAttributes = [.backgroundColor: NSColor(cgColor: theme[.selection].cgColor) ?? .selectedTextBackgroundColor]

            let paragraph = NSMutableParagraphStyle()
            paragraph.baseWritingDirection =
                switch configuration.writingDirection {
                case .leftToRight: .leftToRight
                case .rightToLeft: .rightToLeft
                default: .natural
                }
            paragraph.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: font]).width * CGFloat(configuration.tabWidth)
            paragraph.tabStops = []
            textView.defaultParagraphStyle = paragraph
            textView.typingAttributes = [.font: font, .foregroundColor: foreground, .paragraphStyle: paragraph]

            gutterView.font = NSFont.monospacedDigitSystemFont(ofSize: max(10, configuration.fontSize - 1), weight: .regular)
            let wraps = configuration.wrapsLines
            textView.isHorizontallyResizable = !wraps
            textView.autoresizingMask = wraps ? [.width] : []
            var style = scrollView.style
            style.axes = wraps ? [.vertical] : [.vertical, .horizontal]
            style.floatingAccessories = configuration.showsLineNumbers ? [.leadingGutter] : []
            (scrollView.style == style ? nil : style).map { scrollView.style = $0 }
            scrollView.leadingAccessoryView = configuration.showsLineNumbers ? gutterView : nil
            refreshGutterWidth()
            syncContainerWidth()
        }
    }

    private func replaceText(_ content: EditorDocument.Content) {
        if let storage = documentStorage {
            let replacement =
                switch content {
                case .source(let string): NSAttributedString(string: string)
                case .attributed(let text): NSAttributedString(text)
                }
            gutterView.lineIndex = CodeLineIndex(text: replacement.string)
            switch textView.textLayoutManager {
            case nil: storage.setAttributedString(replacement)
            case .some: contentStorage.performEditingTransaction { storage.setAttributedString(replacement) }
            }
            refreshGutterWidth()
        }
    }

    private func syncTypingAttributes(_ attributes: AttributeContainer?) {
        switch attributes {
        case let attributes?:
            var character = AttributedString(" ")
            character.mergeAttributes(attributes)
            textView.typingAttributes = unsafe NSAttributedString(character).attributes(at: 0, effectiveRange: nil)
        case nil: break
        }
    }

    // --- [LAYOUT]

    private func syncContainerWidth() {
        let viewportWidth = scrollView.insetClipView.bounds.width
        let usableWidth = viewportWidth - 2 * textView.textContainerInset.width
        let width = configuration.wrapsLines ? max(1, usableWidth) : CGFloat.greatestFiniteMagnitude
        (configuration.wrapsLines && usableWidth > 0 && textView.frame.width != viewportWidth ? viewportWidth : nil).map { width in
            textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
        }
        (textContainer.containerSize.width != width ? width : nil).map { width in textContainer.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude) }
    }

    private func saveScroll() { editor?.session.scrollOrigin = pendingRestoration ?? scrollView.insetClipView.bounds.origin }

    private func restoreScroll() {
        let clip = scrollView.insetClipView
        let size = clip.bounds.size
        switch pendingRestoration {
        case let origin? where size.width > 0 && size.height > 0 && !isProgrammaticUpdate:
            pendingRestoration = nil
            (origin == .zero ? nil : textView.textLayoutManager)?.ensureLayout(for: CGRect(origin: origin, size: size))
            clip.scroll(to: clip.constrainBoundsRect(CGRect(origin: origin, size: size)).origin)
            scrollView.reflectScrolledClipView(clip)
        default: break
        }
    }

    // --- [RENDERING]

    private func clearHighlight() {
        highlightTask?.cancel()
        highlightTask = nil
        highlightKey = nil
        highlight = nil
        needsMarkdownLayout = false
    }

    private func requestHighlight(for document: EditorDocument, mode: EditorHost.Mode) {
        let request = parking.isParked ? nil : mode.provider.map { HighlightRequest(document: document.id, revision: document.revision, provider: $0) }
        switch request {
        case highlightKey: break
        case nil: clearHighlight()
        case let key?:
            clearHighlight()
            highlightKey = key
            let source = document.content.string
            highlightTask = Task { [weak self] in
                let result: Highlight? =
                    switch mode {
                    case .code(let provider): await provider?.render(source).flatMap { snapshot in snapshot.matches(source) ? .code(snapshot) : nil }
                    case .markdown(let configuration): .markdown(await MarkdownSourceRendering.render(source, configuration: configuration))
                    case .attributed: nil
                    }
                switch self {
                case let controller?
                where !Task.isCancelled && controller.highlightKey == key && controller.editor?.document.id == key.document && controller.editor?.document.revision == key.revision:
                    controller.highlightTask = nil
                    controller.highlight = result
                    controller.needsMarkdownLayout =
                        switch result {
                        case .markdown: true
                        case .code, nil: false
                        }
                    controller.invalidateSyntax()
                    controller.refreshMarkdownLayout()
                case .some, nil: break
                }
            }
        }
    }

    private func refreshMarkdownLayout() {
        if needsMarkdownLayout, !isEditingTransaction, parking.requestRestyle() {
            needsMarkdownLayout = false
            layoutManager.invalidateLayout(for: contentStorage.documentRange)
        }
    }

    private var activeLine: Int? {
        let range = textView.selectedRange()
        return configuration.highlightsCurrentLine && range.location != NSNotFound ? gutterView.lineIndex.lineIndex(atUTF16Offset: range.location) : nil
    }

    private func updateFind() {
        let find = editor?.findQuery
        matchRanges = find?.matches(in: textView.string) ?? []
        let next = find?.activeRange.flatMap { range in matchRanges.contains(range) ? range : nil }
        switch (isEditingTransaction || parking.isParked, next) {
        case (false, let range?) where range != lastFindTarget:
            lastFindTarget = range
            textView.scrollRangeToVisible(range)
        case (false, nil): lastFindTarget = nil
        default: break
        }
    }

    private func invalidateSyntax() {
        pendingRendering = RangeSet(0..<gutterView.lineIndex.utf16Length)
        let viewport = !isEditingTransaction && parking.requestRestyle() ? textView.textLayoutManager?.textViewportLayoutController : nil
        viewport.map { controller in
            controller.viewportRange.map(invalidatePendingRendering)
            textView.needsDisplay = true
        }
    }

    private func invalidatePendingRendering(in range: NSTextRange) {
        let ready = !pendingRendering.isEmpty && !isEditingTransaction && parking.requestRestyle()
        switch ready ? offsets(of: range) : nil {
        case let visible? where !pendingRendering.isDisjoint(RangeSet(visible)):
            pendingRendering.remove(contentsOf: visible)
            layoutManager.invalidateRenderingAttributes(for: range)
        default: break
        }
    }

    private func offsets(of range: NSTextRange) -> Range<Int>? {
        let start = contentStorage.documentRange.location
        let lower = contentStorage.offset(from: start, to: range.location)
        let upper = contentStorage.offset(from: start, to: range.endLocation)
        return lower >= 0 && upper > lower && upper <= gutterView.lineIndex.utf16Length ? lower..<upper : nil
    }

    private func validateRenderingAttributes(_ fragment: NSTextLayoutFragment) {
        switch (offsets(of: fragment.rangeInElement), gutterView.resolvedTheme) {
        case (let visible?, let theme?):
            pendingRendering.remove(contentsOf: visible)
            layoutManager.setRenderingAttributes([:], for: fragment.rangeInElement)
            if !isEditingTransaction {
                let spans = highlight?.spans ?? []
                let start = spans.partitioningIndex { span in span.range.upperBound > visible.lowerBound }
                spans[start...].prefix { span in span.range.location < visible.upperBound }.forEach { span in
                    applyRenderingColor(theme[span.role], key: .foregroundColor, range: span.range, within: visible)
                }
                let matchStart = matchRanges.partitioningIndex { range in range.upperBound > visible.lowerBound }
                let active = editor?.findQuery?.activeRange
                matchRanges[matchStart...].prefix { range in range.location < visible.upperBound }.forEach { range in
                    applyRenderingColor(theme[range == active ? .activeFindMatch : .findMatch], key: .backgroundColor, range: range, within: visible)
                }
            }
        default: break
        }
    }

    private func applyRenderingColor(_ color: PerceptualColor, key: NSAttributedString.Key, range: NSRange, within fragment: Range<Int>) {
        let lower = max(range.location, fragment.lowerBound)
        let upper = min(range.upperBound, fragment.upperBound)
        let docStart = contentStorage.documentRange.location
        let locations = upper > lower ? contentStorage.location(docStart, offsetBy: lower).flatMap { start in contentStorage.location(docStart, offsetBy: upper).map { (start, $0) } } : nil
        locations.flatMap { start, end in NSTextRange(location: start, end: end) }.flatMap { textRange in NSColor(cgColor: color.cgColor).map { (textRange, $0) } }.map { textRange, value in
            layoutManager.addRenderingAttribute(key, value: value, for: textRange)
        }
    }

    private func refreshGutter() { (parking.requestGutterRefresh() ? gutterView : nil)?.needsDisplay = true }

    private func refreshGutterWidth() {
        let width = gutterView.fittingSize.width
        let previous = exchange(&gutterWidth, with: width)
        (previous == width ? nil : scrollView)?.tile()
    }

    // --- [DELEGATE]

    func textViewWritingToolsWillBegin(_: NSTextView) {
        writingToolsActive = true
        editor?.session.hasActiveInput = true
    }

    func textViewWritingToolsDidEnd(_: NSTextView) {
        writingToolsActive = false
        editor?.session.hasActiveInput = isEditingTransaction
        publishNativeEdit()
    }

    func textStorage(_ storage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters), !isProgrammaticUpdate else { return }
        gutterView.lineIndex.update(text: storage.string as NSString, editedRange: range)
        hasUncommittedText = true
        let moved = nativeFolds.translated(by: delta, replacing: NSRange(location: range.location, length: range.length - delta))
        nativeFolds = gutterView.lineIndex.completeLineFolds(moved)
        clearHighlight()
        pendingRendering = RangeSet(0..<gutterView.lineIndex.utf16Length)
    }

    func textDidChange(_: Notification) { publishNativeEdit() }

    private func publishNativeEdit() {
        guard let current = editor, let revision = mountedRevision, !isProgrammaticUpdate, !isEditingTransaction else { return }
        hasUncommittedText = false
        let document = current.document
        let incoming = pendingEditor
        if document.revision == revision {
            let content: EditorDocument.Content =
                switch document.content {
                case .source: .source(textView.string)
                case .attributed: .attributed(documentStorage.map { AttributedString($0) } ?? AttributedString(textView.string))
                }
            current.session.affinity = textView.selectionAffinity
            let ranges = textView.selectedRanges.map(\.rangeValue)
            let position = EditorSession.Position(selections: ranges, folds: nativeFolds, typing: current.session.position.typing)
            document.commit(content, selection: position.selecting(ranges, in: content.string), in: current.session, at: revision)
            mountedRevision = document.revision
            gutterView.folds = current.session.folds
            requestHighlight(for: document, mode: current.mode)
            updateFind()
            refreshGutterWidth()
            invalidateSyntax()
            refreshMarkdownLayout()
            refreshGutter()
            reportSelection()
        }
        switch incoming {
        case let request?: mount(request)
        case nil where mountedRevision != document.revision: mount(current)
        default: break
        }
    }

    func textViewDidChangeSelection(_: Notification) {
        switch (editor, isProgrammaticUpdate || isEditingTransaction || hasUncommittedText) {
        case (let current?, false) where current.document.revision == mountedRevision:
            current.session.affinity = textView.selectionAffinity
            current.session.select(textView.selectedRanges.map(\.rangeValue))
            reportSelection()
        default: break
        }
    }

    private func reportSelection() {
        let line = activeLine
        let previous = exchange(&gutterView.activeLineIndex, with: line)
        (previous == line ? nil : textView)?.needsDisplay = true
        (previous == line ? nil : self)?.refreshGutter()
        editor.map { editor in editor.onSelectionChange?(editor.session.selectedRanges, editor.session.selectedRanges.map { range in gutterView.lineIndex.position(atUTF16Offset: range.location) }) }
    }

    private func perform(_ command: CodeEditingCommand) -> Bool {
        switch (editor, isEditingTransaction, configuration.isEditable) {
        case (let current?, false, true) where !current.document.content.isAttributed && mountedRevision == current.document.revision:
            current.session.perform(command, tabWidth: configuration.tabWidth)
            mount(current)
            return true
        default: return false
        }
    }

    func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertTab(_:)) where view.selectedRanges.count > 1 || view.selectedRange().length > 0: perform(.indentLines)
        case #selector(NSResponder.insertBacktab(_:)): perform(.outdentLines)
        default: false
        }
    }

    func textContentManager(_: NSTextContentManager, shouldEnumerate element: NSTextElement, options _: NSTextContentManager.EnumerationOptions) -> Bool {
        element.elementRange.flatMap(offsets).map { range in !nativeFolds.contains { fold in fold.lowerBound <= range.lowerBound && fold.upperBound >= range.upperBound } } ?? true
    }

    func textContentStorage(_ content: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        let state = (editor, content.textStorage, fontContext)
        switch state {
        case (let host?, let storage?, let fontContext?) where range.upperBound <= storage.length:
            let attributed = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
            let font: Font =
                switch host.mode {
                case .code: .system(size: configuration.fontSize, design: .monospaced)
                case .attributed, .markdown: host.theme.typography.body
                }
            let plain = gutterView.resolvedTheme.flatMap { NSColor(cgColor: $0[.plain].cgColor) } ?? .labelColor
            let whole = NSRange(location: 0, length: attributed.length)
            let paragraph = textView.defaultParagraphStyle ?? NSParagraphStyle.default
            switch host.document.content {
            case .source:
                attributed.addAttributes([.font: font.resolve(in: fontContext).ctFont as NSFont, .foregroundColor: plain, .paragraphStyle: paragraph], range: whole)
                let runs = markdownRuns
                let start = runs.partitioningIndex { run in run.range.upperBound > range.location }
                runs[start...].prefix { run in run.range.location < range.upperBound }.forEach { run in
                    let intersection = NSIntersectionRange(range, run.range)
                    let header = run.level.map { host.theme.typography.font(for: [Typography.Role.title, .title2, .title3, .headline][min(max(1, $0), 4) - 1]) }
                    let styled = (header ?? font).formatted(run.intent).resolve(in: fontContext).ctFont as NSFont
                    let local = NSRange(location: intersection.location - range.location, length: intersection.length)
                    attributed.addAttribute(.font, value: styled, range: local)
                    if run.intent.contains(.strikethrough) { attributed.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: local) }
                    run.target.map { target in attributed.addAttribute(.link, value: target.url, range: local) }
                    run.role.flatMap { role in gutterView.resolvedTheme.flatMap { NSColor(cgColor: $0[role].cgColor) } }.map { color in
                        attributed.addAttribute(.foregroundColor, value: color, range: local)
                    }
                }
            case .attributed: attributed.applyEditorFormatting(font: font, foreground: plain, context: fontContext)
            }
            return NSTextParagraph(attributedString: attributed)
        default: return nil
        }
    }

    func textView(_: NSTextView, clickedOnLink link: Any, at index: Int) -> Bool {
        switch (editor?.mode, link as? URL) {
        case (.markdown(let configuration), let url?):
            let target = markdownRuns.first { run in NSLocationInRange(index, run.range) && run.target?.url == url }?.target ?? .document(url)
            return configuration.open?(target) ?? false
        default: return false
        }
    }
}

struct EditorHost: NSViewRepresentable {
    enum Mode: Equatable, Sendable {
        case code(CodeHighlighter?)
        case markdown(MarkdownEditingConfiguration)
        case attributed

        var usesSourceTypography: Bool {
            switch self {
            case .code: true
            case .markdown, .attributed: false
            }
        }

        var provider: UUID? {
            switch self {
            case .code(let provider): provider?.id
            case .markdown(let configuration): configuration.id
            case .attributed: nil
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.code, .code), (.markdown, .markdown): lhs.provider == rhs.provider
            case (.attributed, .attributed): true
            default: false
            }
        }
    }

    let title: LocalizedStringResource
    let session: EditorSession
    let presentation: EditorSession.Presentation
    let mode: Mode
    let configuration: CodeEditorConfiguration
    var diffMarkers: [Int: CodeDiffMarker] = [:]
    var findQuery: FindQuery?
    var breakpoints: Binding<Set<Int>>?
    var scrollToken: ScrollToken?
    var onSelectionChange: (@MainActor ([NSRange], [CodeLinePosition]) -> Void)?
    var onFocusChange: (@MainActor (Bool) -> Void)?

    @Environment(\.theme) var theme
    @Environment(\.locale) var locale
    @Environment(\.syntaxTheme) var syntaxTheme
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.resolvedFocusModality) var focusModality
    @Environment(\.renderActivity) var renderActivity
    @Environment(\.windowState) var windowState
    @Environment(\.isEnabled) var isEnabled
    @Environment(\.fontResolutionContext) var fontContext

    var document: EditorDocument { session.document }

    func makeCoordinator() -> EditorTextController { EditorTextController() }

    func makeNSView(context: Context) -> NativeScrollView {
        context.coordinator.sync(self)
        return context.coordinator.scrollView
    }

    func updateNSView(_: NativeScrollView, context: Context) { context.coordinator.sync(self) }

    static func dismantleNSView(_: NativeScrollView, coordinator: EditorTextController) { coordinator.detach() }
}
