internal import Algorithms
internal import AppKit
internal import Color
private import Containers
public import Foundation
public import SwiftUI
internal import os

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class EditorTextView: NSTextView {
    // --- [STATE]

    var onFragmentLayout: (@MainActor (NSTextRange) -> Void)?
    var onViewportLayout: (@MainActor () -> Void)?
    var currentLineColor: NSColor?
    var findInsertionPoint: (location: Int, color: NSColor)?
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
        switch ink.flatMap({ ink in
            textLayoutManager.flatMap { manager in
                manager.textContentManager.flatMap { content in
                    content.location(content.documentRange.location, offsetBy: selection.location).flatMap { location in
                        manager.textLayoutFragment(for: location).map { fragment in (color: ink, frame: fragment.layoutFragmentFrame) }
                    }
                }
            }
        }) {
        case let hit?:
            hit.color.setFill()
            NSRect(x: rect.minX, y: hit.frame.minY + textContainerOrigin.y, width: rect.width, height: hit.frame.height).intersection(rect).fill()
        case nil: break
        }
        switch (findInsertionPoint, textLayoutManager) {
        case (let insertion?, let manager?):
            let carets = manager.textContentManager.flatMap { content in content.location(content.documentRange.location, offsetBy: insertion.location) }
            switch carets.flatMap({ NSTextRange(location: $0, end: nil) }) {
            case let caret?:
                let origin = textContainerOrigin
                let pixel = convertFromBacking(CGSize(width: 1, height: 1)).width
                manager.enumerateTextSegments(in: caret, type: .selection, options: .rangeNotRequired) { _, frame, _, _ in
                    insertion.color.setFill()
                    CGRect(x: frame.minX + origin.x, y: frame.minY + origin.y, width: pixel, height: frame.height).intersection(rect).fill()
                    return false
                }
            case nil: break
            }
        default: break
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
        switch opened ? nil : event {
        case let event?: super.mouseDown(with: event)
        case nil: break
        }
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let command: CodeEditingCommand? =
            switch modifiers == [.command, .control] ? event.specialKey : nil {
            case .upArrow: .moveLinesUp
            case .downArrow: .moveLinesDown
            case .leftArrow: .toggleFold
            default: nil
            }
        switch command {
        case let command? where onLineCommand?(command) == true: break
        default: super.keyDown(with: event)
        }
    }

    // --- [VIEWPORT]

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onViewportLayout?()
    }

    override func textViewportLayoutController(_ controller: NSTextViewportLayoutController, configureRenderingSurfaceFor fragment: NSTextLayoutFragment) {
        onFragmentLayout?(fragment.rangeInElement)
        super.textViewportLayoutController(controller, configureRenderingSurfaceFor: fragment)
    }

    override func textViewportLayoutControllerDidLayout(_ controller: NSTextViewportLayoutController) {
        super.textViewportLayoutControllerDidLayout(controller)
        onViewportLayout?()
    }
}

@MainActor final class EditorScrollView: NSScrollView {
    var motionScale = MotionScale.standard
    var isRightToLeft = false {
        didSet { (oldValue == isRightToLeft ? nil : self)?.tile() }
    }
    var leadingGutterView: NSView? {
        didSet {
            switch oldValue {
            case let previous? where previous !== leadingGutterView && (unsafe previous.superview) === self: previous.removeFromSuperview()
            default: break
            }
            switch leadingGutterView {
            case let gutter? where (unsafe gutter.superview) !== self: addSubview(gutter)
            default: break
            }
            tile()
        }
    }

    private var token: ScrollToken?
    private var tokenObserver: UUID?
    private var lastObservedGeneration: UInt64 = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        scrollerStyle = .overlay
        autohidesScrollers = true
        hasVerticalScroller = true
        hasHorizontalScroller = true
        automaticallyAdjustsContentInsets = false
        contentView.postsBoundsChangedNotifications = true
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit {
        switch (token, tokenObserver) {
        case (let active?, let observer?): active.removeObserver(observer)
        default: break
        }
    }

    override func tile() {
        super.tile()
        switch leadingGutterView {
        case let gutter?:
            let width = min(bounds.width, max(0, gutter.fittingSize.width))
            let contentWidth = max(0, bounds.width - width)
            let (gutterX, contentX): (CGFloat, CGFloat) = isRightToLeft ? (bounds.maxX - width, bounds.minX) : (bounds.minX, bounds.minX + width)
            gutter.frame = NSRect(x: gutterX, y: bounds.minY, width: width, height: bounds.height)
            contentView.frame = NSRect(x: contentX, y: bounds.minY, width: contentWidth, height: bounds.height)
            switch verticalScroller {
            case let scroller? where !scroller.isHidden:
                let scrollerX = isRightToLeft ? bounds.minX : max(contentX, bounds.maxX - scroller.frame.width)
                scroller.frame = NSRect(x: scrollerX, y: bounds.minY, width: scroller.frame.width, height: bounds.height)
            default: break
            }
            switch horizontalScroller {
            case let scroller? where !scroller.isHidden:
                scroller.frame = NSRect(x: contentX, y: bounds.maxY - scroller.frame.height, width: contentWidth, height: scroller.frame.height)
            default: break
            }
        case nil: break
        }
    }

    func attachToken(_ next: ScrollToken?) {
        switch (token, next) {
        case (let current?, let incoming?) where current === incoming: consumeToken()
        default:
            switch (token, tokenObserver) {
            case (let current?, let observer?): current.removeObserver(observer)
            default: break
            }
            token = next
            tokenObserver = next?.addObserver { [weak self] in self?.consumeToken() }
            lastObservedGeneration = next?.currentGeneration ?? 0
        }
    }

    private func consumeToken() {
        switch token?.consume(lastObserved: &lastObservedGeneration) {
        case let request?: performScroll(to: request.target, motion: request.motion)
        case nil: break
        }
    }

    private func performScroll(to target: ScrollTargetOffset, motion: MotionScale.Token) {
        switch documentView {
        case let document?:
            let visible = contentView.bounds
            let bounds = document.bounds
            let maxX = max(bounds.minX, bounds.maxX - visible.width)
            let maxY = max(bounds.minY, bounds.maxY - visible.height)
            let proposed: CGPoint =
                switch target {
                case .top: CGPoint(x: visible.origin.x, y: bounds.minY)
                case .bottom: CGPoint(x: visible.origin.x, y: maxY)
                case .leading: CGPoint(x: bounds.minX, y: visible.origin.y)
                case .trailing: CGPoint(x: maxX, y: visible.origin.y)
                case .point(let point): point
                case .rect(let rect):
                    CGPoint(
                        x: rect.minX < visible.minX ? rect.minX : rect.maxX > visible.maxX ? rect.maxX - visible.width : visible.minX,
                        y: rect.minY < visible.minY ? rect.minY : rect.maxY > visible.maxY ? rect.maxY - visible.height : visible.minY)
                }
            let clamped = CGPoint(x: min(max(proposed.x, bounds.minX), maxX), y: min(max(proposed.y, bounds.minY), maxY))
            let delta = CGVector(dx: clamped.x - visible.origin.x, dy: clamped.y - visible.origin.y)
            contentView.scroll(to: clamped)
            reflectScrolledClipView(contentView)
            switch (motionScale.spring(for: motion), document.layer) {
            case (let spring?, let layer?):
                ResidualScrollCurve.applyAdditiveFold(to: layer, delta: delta.dx, axis: .horizontal, spring: spring)
                ResidualScrollCurve.applyAdditiveFold(to: layer, delta: delta.dy, axis: .vertical, spring: spring)
            case (nil, let layer?): ResidualScrollCurve.removeAdditiveFolds(from: layer)
            case (_, nil): break
            }
        case nil: break
        }
    }
}

@MainActor final class EditorTextController: NSObject, NSTextViewDelegate, NSTextContentStorageDelegate, @preconcurrency NSTextStorageDelegate {
    // --- [STATE]

    let scrollView: EditorScrollView
    let textView: EditorTextView
    let contentStorage: NSTextContentStorage
    let layoutManager: NSTextLayoutManager
    let textContainer: NSTextContainer
    let gutterView: CodeLineGutterView

    private struct MountedPresentation {
        let host: EditorHost
        var version: EditorDocumentVersion
        let appearance: EditorHost.Appearance
        let configuration: CodeEditorConfiguration
        let layoutDirection: LayoutDirection
        let metrics: EditorMetrics
        let fontContext: Font.Context?
        let find: FindQuery.Presentation?
    }

    private enum Invalidation: CaseIterable { case appearance, configuration, text, analysis, selection, typing, layout, rendering, gutterWidth, gutter }

    private enum Synchronization { case presentation, nativeEdit }

    private enum Phase {
        case unmounted
        case ready(MountedPresentation)
        case nativeInput(MountedPresentation)
        case pendingEdit(MountedPresentation)
        case applyingPresentation
        case publishingEdit
    }

    private struct EditEnvelope {
        var start: Int
        var oldEnd: Int
        var newEnd: Int

        mutating func merge(range: NSRange, delta: Int) {
            let preDeltaUpper = max(newEnd, range.upperBound - delta)
            start = min(start, range.location)
            oldEnd += preDeltaUpper - newEnd
            newEnd = preDeltaUpper + delta
        }
    }

    private enum NativeEdit {
        case clean
        case proposed(EditorSourceEdit)
        case uncommitted(proposed: EditorSourceEdit?, envelope: EditEnvelope, editCount: Int)

        func recording(range: NSRange, delta: Int) -> Self {
            let initial = EditEnvelope(start: range.location, oldEnd: range.location + max(0, range.length - delta), newEnd: range.upperBound)
            switch self {
            case .clean: return .uncommitted(proposed: nil, envelope: initial, editCount: 1)
            case .proposed(let edit): return .uncommitted(proposed: edit, envelope: initial, editCount: 1)
            case .uncommitted(let proposed, var envelope, let count):
                envelope.merge(range: range, delta: delta)
                return .uncommitted(proposed: proposed, envelope: envelope, editCount: count + 1)
            }
        }
    }

    private var mounted: MountedPresentation?
    private var pendingEditor: EditorHost?
    private var updatePhase: Phase?
    private var nativeEdit = NativeEdit.clean
    private var lastPublishedTransaction: (version: EditorDocumentVersion, id: UUID)?
    private var editor: EditorHost? { mounted?.host }

    private var phase: Phase {
        updatePhase ?? mounted.map { presentation in
            let outsideInput: Phase =
                switch nativeEdit {
                case .clean, .proposed: .ready(presentation)
                case .uncommitted: .pendingEdit(presentation)
                }
            return isEditingTransaction ? .nativeInput(presentation) : outsideInput
        } ?? .unmounted
    }

    private struct HighlightRequest: Hashable, Sendable {
        let version: EditorDocumentVersion
        let provider: UUID
    }

    private enum Highlight: Sendable {
        enum Layout: Sendable { case pending, applied }

        case code(CodeSyntaxSnapshot)
        case markdown(MarkdownSourceRendering, Layout)

        var spans: [CodeSyntaxSpan] {
            switch self {
            case .code(let syntax): syntax.renderingSpans
            case .markdown(let markdown, _): markdown.syntax?.renderingSpans ?? []
            }
        }

        func shifted(replacing range: NSRange, delta: Int, documentLength: Int) -> Self {
            switch self {
            case .code(let syntax): .code(CodeSyntaxSnapshot(source: syntax.source, spans: syntax.renderingSpans.shifted(replacing: range, delta: delta, documentLength: documentLength)))
            case .markdown(let markdown, let layout): .markdown(markdown.shifted(replacing: range, delta: delta, documentLength: documentLength), layout)
            }
        }

        func shifted(by edit: EditorSourceEdit, documentLength: Int) -> Self {
            switch self {
            case .code(let syntax): .code(CodeSyntaxSnapshot(source: syntax.source, spans: syntax.renderingSpans.shifted(by: edit, documentLength: documentLength)))
            case .markdown(let markdown, let layout): .markdown(markdown.shifted(by: edit, documentLength: documentLength), layout)
            }
        }
    }

    private var writingToolsActive = false
    private var gutterWidth: CGFloat = 0
    private var nativeFolds = Set<Range<Int>>()
    private var parking = EditorParkingState()
    private var highlightKey: HighlightRequest?
    private var highlightTask: Task<Void, Never>?
    private var highlight: Highlight?
    private var highlightCache = BoundedCache<HighlightRequest, Highlight>(capacity: 16)
    private var pendingRendering = RangeSet<Int>()
    private var pendingRestoration: CGPoint?
    private var configuration: CodeEditorConfiguration { mounted?.configuration ?? CodeEditorConfiguration() }
    private var fontContext: Font.Context? { mounted?.fontContext }
    private var lastFindTarget: NSRange?
    private var fallbackObserver: (any NSObjectProtocol)?
    private var clipBoundsObserver: NotificationCenter.ObservationToken?
    private var liveScrollObservers: [NotificationCenter.ObservationToken] = []

    private var markdownRuns: [MarkdownSourceRendering.Run] {
        switch highlight {
        case .markdown(let result, _): result.runs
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
        scrollView = EditorScrollView(frame: .zero)
        super.init()
        configureTextKit()
    }

    isolated deinit {
        highlightTask?.cancel()
        switch fallbackObserver {
        case let observer?: NotificationCenter.default.removeObserver(observer)
        case nil: break
        }
    }

    private func configureTextKit() {
        contentStorage.delegate = self
        contentStorage.textStorage?.delegate = self
        textView.delegate = self
        textView.allowsUndo = false
        textView.importsGraphics = false
        textView.drawsBackground = true
        textView.usesAdaptiveColorMappingForDarkAppearance = false
        textView.textContainerInset = EditorMetrics.standard.textContainerInset
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textContainer.widthTracksTextView = false
        gutterView.textView = textView
        gutterView.unfold = { [weak controller = self] range in
            switch controller?.phase {
            case .ready(let current) where current.version == current.host.document.version:
                current.host.session.unfold(range)
                controller?.sync(current.host)
            default: break
            }
        }
        scrollView.documentView = textView

        fallbackObserver = NotificationCenter.default.addObserver(forName: NSTextView.willSwitchToNSLayoutManagerNotification, object: textView, queue: nil) { _ in
            Logger(subsystem: "Interface", category: "Editor").error("NSTextView switched to TextKit 1")
        }

        clipBoundsObserver = NotificationCenter.default.addObserver(of: scrollView.contentView as NSView, for: .boundsDidChange) { [weak self] _ in
            self?.syncContainerWidth()
            self?.settleViewport()
            self?.refreshGutter()
        }
        liveScrollObservers = [
            NotificationCenter.default.addObserver(of: scrollView as NSScrollView, for: .willStartLiveScroll) { [weak self] _ in self?.pendingRestoration = nil },
            NotificationCenter.default.addObserver(of: scrollView as NSScrollView, for: .didLiveScroll) { [weak self] _ in self?.pendingRestoration = nil }
        ]

        textView.onFragmentLayout = { [weak self] range in self?.invalidatePendingRendering(in: range) }
        textView.onViewportLayout = { [weak self] in
            self?.settleViewport()
            self?.refreshGutter()
        }
        textView.onInputBoundary = { [weak controller = self] in
            switch controller {
            case let controller?:
                controller.editor?.session.hasActiveInput = controller.isEditingTransaction
                controller.publishNativeEdit()
            case nil: break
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
        highlightCache.removeAll()
        lastPublishedTransaction = nil
        scrollView.attachToken(nil)
        saveScroll()
        editor?.session.hasActiveInput = false
        mounted = nil
        nativeEdit = .clean
        gutterView.breakpoints = nil
        textView.setAccessibilityCustomActions(nil)
        textView.documentUndoManager = nil
    }

    // --- [SYNCHRONIZATION]

    private var isEditingTransaction: Bool { textView.isHandlingInput || textView.hasMarkedText() || writingToolsActive }

    func sync(_ requested: EditorHost) {
        switch phase {
        case .unmounted, .ready: mount(requested)
        case .nativeInput, .pendingEdit, .applyingPresentation, .publishingEdit: pendingEditor = requested
        }
    }

    private func mount(_ requested: EditorHost, after synchronization: Synchronization = .presentation) {
        let incoming = requested.document
        let presentation = requested.session.presentation
        let previous = mounted
        let ownerChanged = previous?.host.session !== requested.session
        let modeChanged = previous?.host.mode != requested.mode
        let version = incoming.version
        let sameTransaction = lastPublishedTransaction.map { $0.version == version && incoming.lastDelta?.transactionID == $0.id } ?? false
        let storageChanged = previous?.version != version && !sameTransaction
        let textChanged = storageChanged || synchronization == .nativeEdit
        let foldChanged = nativeFolds != presentation.position.folds
        let desired = requested.configuration
        let nextConfiguration = CodeEditorConfiguration(
            showsLineNumbers: desired.showsLineNumbers, wrapsLines: desired.wrapsLines, highlightsCurrentLine: desired.highlightsCurrentLine, isEditable: desired.isEditable && requested.isEnabled,
            tabWidth: desired.tabWidth, fontSize: desired.fontSize, writingDirection: desired.writingDirection)
        let configChanged = configuration != nextConfiguration || previous?.layoutDirection != requested.layoutDirection
        let metricsChanged = previous?.metrics != requested.editorMetrics
        let currentAppearance = requested.appearance
        let themeChanged = previous?.appearance != currentAppearance
        let nextFontContext = requested.fontContext
        let typographyChanged = configChanged || metricsChanged || fontContext != nextFontContext || previous?.host.theme.typography != requested.theme.typography
        let scoped = requested.findQuery?.options.contains(.inSelection) == true
        let selectionScopeChanged = scoped && previous?.host.presentation.position.selections != presentation.position.selections
        let findChanged = textChanged || ownerChanged || selectionScopeChanged || previous?.host.findQuery != requested.findQuery
        let find = findChanged ? requested.findQuery?.presentation(in: incoming.content.string, selections: presentation.position.selections) : previous?.find
        let ranges = presentation.position.selections.map { NSValue(range: $0) }
        let selectionChanged = textView.selectedRanges != ranges || textView.selectionAffinity != presentation.position.affinity
        let isOccluded = requested.windowObserver.map { observer in observer.windowNumber != 0 && observer.isOccluded } ?? false
        let parked = requested.renderActivity == .paused || isOccluded
        let parkingChanged = parking.isParked != parked
        let parkingFlush = parking.setParked(parked)
        let configure = themeChanged || typographyChanged || ownerChanged || modeChanged || textView.isRichText != incoming.content.isAttributed
        let gutterChanged = gutterView.diffMarkers != requested.diffMarkers || requested.breakpoints != nil || metricsChanged
        let fullRenderingInvalidation = previous?.find != find || foldChanged || modeChanged || themeChanged || parkingChanged || parkingFlush.flushRestyle || ownerChanged
        let invalidations = Invalidation.allCases.filter { invalidation in
            switch invalidation {
            case .appearance: themeChanged
            case .configuration: configure
            case .text: storageChanged
            case .analysis: textChanged || modeChanged || ownerChanged || parkingChanged
            case .selection: selectionChanged || storageChanged
            case .typing: selectionChanged || storageChanged || configure || previous?.host.presentation.position.typing != presentation.position.typing
            case .layout: foldChanged || typographyChanged || modeChanged || ownerChanged
            case .rendering: textChanged || fullRenderingInvalidation
            case .gutterWidth: synchronization == .nativeEdit || metricsChanged
            case .gutter: textChanged || selectionChanged || themeChanged || configChanged || foldChanged || parkingFlush.flushGutter || gutterChanged
            }
        }

        switch previous?.host.session {
        case let session? where session === requested.session: break
        default:
            saveScroll()
            lastFindTarget = nil
            pendingRestoration = requested.session.scrollOrigin
        }
        pendingEditor = nil
        updatePhase = .applyingPresentation
        mounted = MountedPresentation(
            host: requested, version: version, appearance: currentAppearance, configuration: nextConfiguration, layoutDirection: requested.layoutDirection, metrics: requested.editorMetrics,
            fontContext: nextFontContext, find: find)
        nativeEdit = .clean

        scrollView.motionScale = requested.theme.motion
        textView.documentUndoManager = incoming.undoManager
        textView.focusRingType = requested.focusModality != .pointer ? .exterior : .none
        textView.usesFindBar = requested.findQuery == nil
        textView.setAccessibilityLabel(requested.title.resolved(in: requested.locale))
        gutterView.metrics = requested.editorMetrics
        gutterView.breakpoints = requested.breakpoints
        gutterView.canToggleBreakpoints = requested.isEnabled
        gutterView.diffMarkers = requested.diffMarkers
        let breakpointAction: NSAccessibilityCustomAction? =
            requested.isEnabled && requested.breakpoints != nil
            ? NSAccessibilityCustomAction(name: String(localized: "Toggle Breakpoint", bundle: .module, locale: requested.locale)) { [weak controller = self] in
                controller.map { controller in
                    let line = controller.gutterView.lineIndex.lineIndex(atUTF16Offset: controller.textView.selectedRange().location)
                    return controller.gutterView.toggleBreakpoint(atLine: line)
                } ?? false
            } : nil
        let foldActions: [NSAccessibilityCustomAction] =
            incoming.content.isAttributed
            ? []
            : [
                NSAccessibilityCustomAction(name: String(localized: "Toggle Fold", bundle: .module, locale: requested.locale)) { [weak controller = self] in
                    controller?.perform(.toggleFold) ?? false
                }
            ]
                + (presentation.position.folds.isEmpty
                    ? []
                    : [
                        NSAccessibilityCustomAction(name: String(localized: "Unfold All", bundle: .module, locale: requested.locale)) { [weak controller = self] in
                            controller?.perform(.unfoldAll) ?? false
                        }
                    ])
        let actions = (breakpointAction.map { [$0] } ?? []) + foldActions
        textView.setAccessibilityCustomActions(actions.isEmpty ? nil : actions)
        nativeFolds = presentation.position.folds
        gutterView.folds = presentation.position.folds
        invalidations.forEach { invalidation in
            switch invalidation {
            case .appearance: gutterView.resolvedTheme = currentAppearance.resolved
            case .configuration: applyConfiguration()
            case .text: syncTextStorage(for: incoming, from: previous?.version)
            case .analysis: requestHighlight(for: incoming, mode: requested.mode)
            case .selection: textView.setSelectedRanges(ranges, affinity: presentation.position.affinity, stillSelecting: false)
            case .typing: syncTypingAttributes(presentation.position.typing)
            case .layout: layoutManager.invalidateLayout(for: contentStorage.documentRange)
            case .rendering:
                let insertion = find?.active.flatMap { $0.length == 0 ? $0.location : nil }
                let color = gutterView.resolvedTheme.flatMap { NSColor(cgColor: $0[.activeFindMatch].cgColor) }
                textView.findInsertionPoint = insertion.flatMap { location in color.map { (location, $0) } }
                switch fullRenderingInvalidation {
                case true: invalidateSyntax()
                case false: flushPendingRenderingInViewport()
                }
                refreshMarkdownLayout()
            case .gutterWidth: refreshGutterWidth()
            case .gutter:
                gutterView.activeLineIndex = activeLine
                textView.needsDisplay = textView.needsDisplay || !parking.isParked
                refreshGutter()
            }
        }
        updatePhase = nil
        settleViewport()
        scrollView.attachToken(requested.scrollToken)
        switch synchronization {
        case .nativeEdit: reportSelection()
        case .presentation: break
        }
        switch pendingEditor.take() {
        case let queued?: sync(queued)
        case nil: break
        }
    }

    private func applyConfiguration() {
        switch gutterView.resolvedTheme {
        case let theme?:
            let sourceTypographicRules = editor?.mode.usesSourceTypography == true
            let bodyFont = editor.flatMap { editor in fontContext.map { editor.theme.typography.body.resolve(in: $0).ctFont as NSFont } }
            let codeFont = NSFont.monospacedSystemFont(ofSize: configuration.fontSize, weight: .regular)
            let font = sourceTypographicRules ? codeFont : bodyFont ?? .systemFont(ofSize: NSFont.systemFontSize)
            let metrics = mounted?.metrics ?? .standard
            textView.isEditable = configuration.isEditable
            let isAttributed = editor?.document.content.isAttributed == true
            textView.isRichText = isAttributed
            textView.isAutomaticQuoteSubstitutionEnabled = isAttributed
            textView.isAutomaticDashSubstitutionEnabled = isAttributed
            textView.isAutomaticTextReplacementEnabled = isAttributed
            textView.isAutomaticSpellingCorrectionEnabled = isAttributed
            textView.textContainerInset = metrics.textContainerInset
            textView.backgroundColor = NSColor(cgColor: theme.canvas.cgColor) ?? .textBackgroundColor
            textView.currentLineColor = configuration.highlightsCurrentLine ? NSColor(cgColor: theme[.currentLine].cgColor) : nil
            let foreground = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
            textView.insertionPointColor = foreground
            textView.selectedTextAttributes = [.backgroundColor: NSColor(cgColor: theme[.selection].cgColor) ?? .selectedTextBackgroundColor]

            let environmentDirection = mounted?.layoutDirection ?? .leftToRight
            let effectiveDirection = configuration.writingDirection ?? environmentDirection
            let isRTL = effectiveDirection == .rightToLeft
            let paragraph = NSMutableParagraphStyle()
            paragraph.baseWritingDirection =
                switch configuration.writingDirection {
                case .leftToRight: .leftToRight
                case .rightToLeft: .rightToLeft
                case nil: environmentDirection == .rightToLeft ? .rightToLeft : .natural
                @unknown default: .natural
                }
            paragraph.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: font]).width * CGFloat(configuration.tabWidth)
            paragraph.tabStops = []
            textView.baseWritingDirection = paragraph.baseWritingDirection
            textView.defaultParagraphStyle = paragraph
            textView.typingAttributes = [.font: font, .foregroundColor: foreground, .paragraphStyle: paragraph]

            gutterView.font = NSFont.monospacedDigitSystemFont(ofSize: max(10, configuration.fontSize - 1), weight: .regular)
            gutterView.isRightToLeft = isRTL
            scrollView.isRightToLeft = isRTL
            let wraps = configuration.wrapsLines
            textView.isHorizontallyResizable = !wraps
            textView.autoresizingMask = wraps ? [.width] : []
            scrollView.hasHorizontalScroller = !wraps
            scrollView.leadingGutterView = configuration.showsLineNumbers ? gutterView : nil
            refreshGutterWidth()
            syncContainerWidth()
        case nil: break
        }
    }

    private func syncTextStorage(for document: EditorDocument, from previousVersion: EditorDocumentVersion?) {
        switch (documentStorage, document.lastDelta, previousVersion) {
        case (let storage?, let delta?, let previous?) where delta.from == previous && delta.to == document.version && delta.from.isSameLineage(as: delta.to):
            let attributed: AttributedString? =
                switch document.content {
                case .attributed(let text): text
                case .source: nil
                }
            let applied: Bool =
                switch textView.textLayoutManager {
                case nil: delta.edit.applyingIncrementally(to: storage, attributed: attributed, attributedRanges: delta.attributedRanges)
                case .some:
                    {
                        var succeeded = false
                        contentStorage.performEditingTransaction {
                            succeeded = delta.edit.applyingIncrementally(to: storage, attributed: attributed, attributedRanges: delta.attributedRanges)
                        }
                        return succeeded
                    }()
                }
            switch applied {
            case true:
                gutterView.lineIndex = document.lineIndex
                highlight = highlight?.shifted(by: delta.edit, documentLength: gutterView.lineIndex.utf16Length)
                pendingRendering.insert(contentsOf: delta.lineEdit.affectedUTF16Range)
                refreshGutterWidth()
            case false:
                clearHighlight()
                replaceText(document.content, lineIndex: document.lineIndex)
            }
        default:
            clearHighlight()
            replaceText(document.content, lineIndex: document.lineIndex)
        }
    }

    private func replaceText(_ content: EditorDocument.Content, lineIndex: CodeLineIndex) {
        switch documentStorage {
        case let storage?:
            let replacement =
                switch content {
                case .source(let string): NSAttributedString(string: string)
                case .attributed(let text): NSAttributedString(text)
                }
            gutterView.lineIndex = lineIndex
            switch textView.textLayoutManager {
            case nil: storage.setAttributedString(replacement)
            case .some: contentStorage.performEditingTransaction { storage.setAttributedString(replacement) }
            }
            pendingRendering = RangeSet(0..<gutterView.lineIndex.utf16Length)
            refreshGutterWidth()
        case nil: break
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
        let viewportWidth = scrollView.contentView.bounds.width
        let usableWidth = viewportWidth - 2 * textView.textContainerInset.width
        let width = configuration.wrapsLines ? max(1, usableWidth) : CGFloat.greatestFiniteMagnitude
        switch configuration.wrapsLines && usableWidth > 0 && textView.frame.width != viewportWidth ? viewportWidth : nil {
        case let width?: textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
        case nil: break
        }
        switch textContainer.size.width != width ? width : nil {
        case let width?: textContainer.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        case nil: break
        }
    }

    private func saveScroll() { editor?.session.scrollOrigin = pendingRestoration ?? scrollView.contentView.bounds.origin }

    private func settleViewport() {
        let clip = scrollView.contentView
        switch (unsafe scrollView.window, updatePhase) {
        case (.some, nil) where !clip.bounds.isEmpty && !isEditingTransaction && !parking.isParked:
            switch pendingRestoration.take() {
            case let origin?:
                scrollView.layoutSubtreeIfNeeded()
                let target = CGRect(origin: origin, size: clip.bounds.size)
                switch origin {
                case .zero: break
                default: textView.textLayoutManager?.ensureLayout(for: target)
                }
                clip.scroll(to: clip.constrainBoundsRect(target).origin)
                scrollView.reflectScrolledClipView(clip)
            case nil: break
            }
            switch mounted?.find?.active {
            case let range? where range != lastFindTarget:
                lastFindTarget = range
                textView.scrollRangeToVisible(range)
            case nil: lastFindTarget = nil
            default: break
            }
        default: break
        }
    }

    // --- [RENDERING]

    private func clearHighlight() {
        highlightTask?.cancel()
        highlightTask = nil
        highlightKey = nil
        highlight = nil
    }

    private func requestHighlight(for document: EditorDocument, mode: EditorHost.Mode) {
        let version = document.version
        let request = parking.isParked ? nil : mode.provider.map { HighlightRequest(version: version, provider: $0) }
        switch request {
        case highlightKey: break
        case nil:
            highlightTask?.cancel()
            highlightTask = nil
            highlightKey = nil
            switch mode.provider {
            case nil: highlight = nil
            case .some: break
            }
        case let key?:
            highlightTask?.cancel()
            highlightTask = nil
            let sameLineage = highlightKey.map { $0.version.isSameLineage(as: key.version) && $0.provider == key.provider } ?? false
            switch highlightCache.touch(key) {
            case let cached?:
                highlightKey = key
                highlight = cached
                invalidateSyntax()
                refreshMarkdownLayout()
            case nil:
                switch sameLineage {
                case true: break
                case false: highlight = nil
                }
                highlightKey = key
                let source = document.content.string
                highlightTask = Task { [weak self] in
                    let result: Highlight? =
                        switch mode {
                        case .code(let provider): await provider?.render(source).flatMap { snapshot in snapshot.matches(source) ? .code(snapshot) : nil }
                        case .markdown(let configuration): .markdown(await MarkdownSourceRendering.render(source, configuration: configuration), .pending)
                        }
                    switch self {
                    case let controller?
                    where !Task.isCancelled && controller.highlightKey == key && controller.mounted?.version == key.version && controller.editor?.document.version == key.version:
                        controller.highlightTask = nil
                        controller.highlight = result
                        switch result {
                        case let resolved?: controller.highlightCache[key] = resolved
                        case nil: break
                        }
                        controller.invalidateSyntax()
                        controller.refreshMarkdownLayout()
                    case .some, nil: break
                    }
                }
            }
        }
    }

    private func flushPendingRenderingInViewport() {
        switch !pendingRendering.isEmpty && !isEditingTransaction && parking.requestRestyle() ? textView.textLayoutManager?.textViewportLayoutController : nil {
        case let controller?:
            switch controller.viewportRange {
            case let range?: invalidatePendingRendering(in: range)
            case nil: break
            }
            textView.needsDisplay = true
        case nil: break
        }
    }

    private func refreshMarkdownLayout() {
        switch highlight {
        case .markdown(let result, .pending) where !isEditingTransaction && !parking.isParked:
            highlight = .markdown(result, .applied)
            layoutManager.invalidateLayout(for: contentStorage.documentRange)
        default: break
        }
    }

    private var activeLine: Int? {
        let range = textView.selectedRange()
        return configuration.highlightsCurrentLine && range.location != NSNotFound ? gutterView.lineIndex.lineIndex(atUTF16Offset: range.location) : nil
    }

    private func invalidateSyntax() {
        pendingRendering = RangeSet(0..<gutterView.lineIndex.utf16Length)
        switch !isEditingTransaction && parking.requestRestyle() ? textView.textLayoutManager?.textViewportLayoutController : nil {
        case let controller?:
            switch controller.viewportRange {
            case let range?: invalidatePendingRendering(in: range)
            case nil: break
            }
            textView.needsDisplay = true
        case nil: break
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
            switch phase {
            case .nativeInput, .unmounted: break
            case .ready, .pendingEdit, .applyingPresentation, .publishingEdit:
                let spans = highlight?.spans ?? []
                let start = spans.partitioningIndex { span in span.range.upperBound > visible.lowerBound }
                spans[start...].prefix { span in span.range.location < visible.upperBound }.forEach { span in
                    applyRenderingColor(theme[span.role], key: .foregroundColor, range: span.range, within: visible)
                }
                switch mounted?.find {
                case let find?:
                    let matchStart = find.matches.partitioningIndex { range in range.upperBound > visible.lowerBound }
                    find.matches[matchStart...].prefix { range in range.location < visible.upperBound }.forEach { range in
                        applyRenderingColor(theme[range == find.active ? .activeFindMatch : .findMatch], key: .backgroundColor, range: range, within: visible)
                    }
                case nil: break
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
        switch locations.flatMap({ start, end in NSTextRange(location: start, end: end) }).flatMap({ textRange in NSColor(cgColor: color.cgColor).map { (range: textRange, value: $0) } }) {
        case let attribute?: layoutManager.addRenderingAttribute(key, value: attribute.value, for: attribute.range)
        case nil: break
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

    func textView(_: NSTextView, shouldChangeTextInRanges ranges: [NSValue], replacementStrings: [String]?) -> Bool {
        switch phase {
        case .ready, .nativeInput:
            let length = gutterView.lineIndex.utf16Length
            switch (nativeEdit, replacementStrings) {
            case (.clean, let replacements?), (.proposed, let replacements?):
                let pairs = zip(ranges.map(\.rangeValue), replacements).sorted { lhs, rhs in lhs.0.location < rhs.0.location }
                let valid =
                    ranges.count == replacements.count && pairs.allSatisfy { range, _ in (0...length).contains(range.location) && (0...length - range.location).contains(range.length) }
                    && pairs.adjacentPairs().allSatisfy { left, right in left.0.upperBound <= right.0.location }
                let edit = valid ? EditorSourceEdit(pairs.map { range, replacement in .init(range: range, text: replacement) }) : nil
                nativeEdit = edit.map(NativeEdit.proposed) ?? .clean
            default: break
            }
        case .unmounted, .pendingEdit, .applyingPresentation, .publishingEdit: break
        }
        return true
    }

    func textStorage(_ storage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        switch (phase, editedMask.intersection(.editedCharacters)) {
        case (.ready, .editedCharacters), (.nativeInput, .editedCharacters), (.pendingEdit, .editedCharacters):
            pendingRestoration = nil
            let lineEdit = gutterView.lineIndex.update(text: storage.string as NSString, editedRange: range, changeInLength: delta)
            nativeEdit = nativeEdit.recording(range: range, delta: delta)
            let replaced = NSRange(location: range.location, length: max(0, range.length - delta))
            let moved = nativeFolds.translated(by: delta, replacing: replaced)
            nativeFolds = gutterView.lineIndex.completeLineFolds(moved)
            highlightTask?.cancel()
            highlightTask = nil
            highlightKey = nil
            highlight = highlight?.shifted(replacing: replaced, delta: delta, documentLength: gutterView.lineIndex.utf16Length)
            pendingRendering.insert(contentsOf: lineEdit.affectedUTF16Range)
        default: break
        }
    }

    func textDidChange(_: Notification) { publishNativeEdit() }

    private func publishNativeEdit() {
        switch phase {
        case .ready(let installation), .pendingEdit(let installation):
            let current = installation.host
            let document = current.document
            let changes = exchange(&nativeEdit, with: .clean)
            updatePhase = .publishingEdit
            switch document.version {
            case installation.version:
                let content: EditorDocument.Content =
                    switch document.content {
                    case .source: .source(textView.string)
                    case .attributed: .attributed(documentStorage.map { AttributedString($0) } ?? AttributedString(textView.string))
                    }
                let storageText = (documentStorage?.string ?? textView.string) as NSString
                let edit: EditorSourceEdit? =
                    switch changes {
                    case .uncommitted(let proposed?, let envelope, let editCount)
                    where editCount > 1 && proposed.changeCount == editCount && proposed.totalUTF16Delta == envelope.newEnd - envelope.oldEnd && proposed.matchesInsertedSlices(in: storageText):
                        proposed
                    case .uncommitted(_, let envelope, _):
                        envelope.start >= 0 && envelope.oldEnd >= envelope.start && envelope.newEnd >= envelope.start && envelope.newEnd <= storageText.length
                            ? EditorSourceEdit([.init(range: NSRange(envelope.start..<envelope.oldEnd), text: storageText.substring(with: NSRange(envelope.start..<envelope.newEnd)))]) : nil
                    case .clean, .proposed: nil
                    }
                let ranges = textView.selectedRanges.map(\.rangeValue)
                let folds = edit.map { edit in gutterView.lineIndex.completeLineFolds(edit.translate(current.session.folds)) } ?? nativeFolds
                let position = EditorSession.Position(selections: ranges, folds: folds, typing: current.session.position.typing, affinity: textView.selectionAffinity)
                let transactionID = UUID()
                document.commit(
                    content, selection: position.selecting(ranges, in: content.string), in: current.session, at: installation.version.revision, version: installation.version,
                    transactionID: transactionID, edit: edit)
                switch document.version != installation.version {
                case true:
                    lastPublishedTransaction = (document.version, transactionID)
                    mounted?.version = document.version
                case false: break
                }
                let synchronization: Synchronization =
                    switch changes {
                    case .uncommitted: .nativeEdit
                    case .clean, .proposed: document.version == installation.version ? .presentation : .nativeEdit
                    }
                switch (synchronization, pendingEditor) {
                case (.presentation, nil):
                    updatePhase = nil
                    settleViewport()
                case (.nativeEdit, let next?) where next.session !== current.session:
                    reportSelection()
                    updatePhase = nil
                    mount(pendingEditor.take() ?? next)
                default:
                    updatePhase = nil
                    mount(pendingEditor.take() ?? current, after: synchronization)
                }
            default:
                updatePhase = nil
                mount(pendingEditor.take() ?? current)
            }
        case .unmounted, .nativeInput, .applyingPresentation, .publishingEdit: break
        }
    }

    func textViewDidChangeSelection(_: Notification) {
        switch phase {
        case .ready(let installation):
            let current = installation.host
            switch current.document.version {
            case installation.version:
                current.session.position = current.session.position.selecting(textView.selectedRanges.map(\.rangeValue), in: current.document.content.string, affinity: textView.selectionAffinity)
                reportSelection()
            default: break
            }
        default: break
        }
    }

    private func reportSelection() {
        let line = activeLine
        let previous = exchange(&gutterView.activeLineIndex, with: line)
        (previous == line ? nil : textView)?.needsDisplay = true
        (previous == line ? nil : self)?.refreshGutter()
        switch editor {
        case let editor?: editor.onSelectionChange?(editor.session.selectedRanges, editor.session.selectedRanges.map { range in gutterView.lineIndex.position(atUTF16Offset: range.location) })
        case nil: break
        }
    }

    private func perform(_ command: CodeEditingCommand) -> Bool {
        let mutatesText: Bool =
            switch command {
            case .moveLinesUp, .moveLinesDown, .indentLines, .outdentLines: true
            case .toggleFold, .unfoldAll: false
            }
        switch phase {
        case .ready(let installation)
        where (!mutatesText || configuration.isEditable) && !installation.host.document.content.isAttributed && installation.version == installation.host.document.version:
            let current = installation.host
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
                case .markdown: host.theme.typography.body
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
                    switch run.intent.intersection(.strikethrough) {
                    case .strikethrough: attributed.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: local)
                    default: break
                    }
                    switch run.target {
                    case let target?: attributed.addAttribute(.link, value: target.url, range: local)
                    case nil: break
                    }
                    switch run.role.flatMap({ role in gutterView.resolvedTheme.flatMap { NSColor(cgColor: $0[role].cgColor) } }) {
                    case let color?: attributed.addAttribute(.foregroundColor, value: color, range: local)
                    case nil: break
                    }
                }
            case .attributed: break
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
    struct Appearance: Equatable {
        let syntax: SyntaxTheme
        let palette: Palette
        let colorScheme: ColorScheme
        let contrast: ColorSchemeContrast

        var resolved: ResolvedSyntaxTheme { syntax.resolved(palette: palette, colorScheme: colorScheme, contrast: contrast) }
    }

    enum Mode: Equatable, Sendable {
        case code(CodeHighlighter?)
        case markdown(MarkdownEditingConfiguration)

        var usesSourceTypography: Bool {
            switch self {
            case .code: true
            case .markdown: false
            }
        }

        var provider: UUID? {
            switch self {
            case .code(let provider): provider?.id
            case .markdown(let configuration): configuration.id
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.code, .code), (.markdown, .markdown): lhs.provider == rhs.provider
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
    @Environment(\.editorMetrics) var editorMetrics
    @Environment(\.locale) var locale
    @Environment(\.layoutDirection) var layoutDirection
    @Environment(\.syntaxTheme) var syntaxTheme
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.effectiveColorSchemeContrast) var contrast
    @Environment(\.resolvedFocusModality) var focusModality
    @Environment(\.renderActivity) var renderActivity
    @Environment(\.windowObserver) var windowObserver
    @Environment(\.isEnabled) var isEnabled
    @Environment(\.fontResolutionContext) var fontContext

    var document: EditorDocument { session.document }
    var appearance: Appearance { Appearance(syntax: syntaxTheme, palette: theme.colors, colorScheme: colorScheme, contrast: contrast) }

    func makeCoordinator() -> EditorTextController { EditorTextController() }

    func makeNSView(context: Context) -> EditorScrollView {
        context.coordinator.sync(self)
        return context.coordinator.scrollView
    }

    func updateNSView(_: EditorScrollView, context: Context) { context.coordinator.sync(self) }

    static func dismantleNSView(_: EditorScrollView, coordinator: EditorTextController) { coordinator.detach() }
}
