internal import Algorithms
internal import AppKit
internal import Color
public import Foundation
public import SwiftUI
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class EditorTextController: NSObject, NSTextViewDelegate, NSTextContentStorageDelegate, @preconcurrency NSTextStorageDelegate {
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

    let scrollView: EditorViewport
    private let contentStorage: NSTextContentStorage
    private let layoutManager: NSTextLayoutManager
    private let gutterView: CodeLineGutterView

    private var mounted: MountedPresentation?
    private var pendingEditor: EditorHost?
    private var updatePhase: Phase?
    private var nativeEdit = NativeEdit.clean
    private var lastPublishedTransaction: (version: EditorDocumentVersion, id: UUID)?
    private var isRewriting = false
    private var nativeFolds = Set<Range<Int>>()
    private var parking = EditorParkingState()
    private let highlighting = EditorHighlighting()
    private var pendingRendering = RangeSet<Int>()
    private var fallbackObserver: (any NSObjectProtocol)?

    override init() {
        contentStorage = NSTextContentStorage()
        layoutManager = NSTextLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        contentStorage.addTextLayoutManager(layoutManager)
        layoutManager.textContainer = textContainer
        gutterView = CodeLineGutterView(frame: .zero)
        scrollView = EditorViewport(textContainer: textContainer)
        super.init()
        configureTextKit()
    }

    isolated deinit {
        switch fallbackObserver {
        case let observer?: NotificationCenter.default.removeObserver(observer)
        case nil: break
        }
    }

    private var textView: EditorTextView { scrollView.textView }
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

    private var configuration: CodeEditorConfiguration { mounted?.configuration ?? CodeEditorConfiguration() }
    private var fontContext: Font.Context? { mounted?.fontContext }
    private var codeFont: Font? { configuration.fontSize.map { size in .system(size: size, design: .monospaced) } ?? editor?.theme.typography.code }

    private var documentStorage: NSTextStorage? { textView.textLayoutManager == nil ? unsafe textView.textStorage : contentStorage.textStorage }

    private var isEditingTransaction: Bool { textView.isHandlingInput || textView.hasMarkedText() || (isRewriting && textView.showsRewrite) }

    private var activeLine: Int? {
        let range = textView.selectedRange()
        return configuration.highlightsCurrentLine && range.location != NSNotFound ? gutterView.lineIndex.lineIndex(atUTF16Offset: range.location) : nil
    }

    private func offsets(of range: NSTextRange) -> Range<Int>? {
        let start = contentStorage.documentRange.location
        let lower = contentStorage.offset(from: start, to: range.location)
        let upper = contentStorage.offset(from: start, to: range.endLocation)
        return lower >= 0 && upper > lower && upper <= gutterView.lineIndex.utf16Length ? lower..<upper : nil
    }

    private func textRange(_ range: Range<Int>) -> NSTextRange? {
        let start = contentStorage.documentRange.location
        return contentStorage.location(start, offsetBy: range.lowerBound).flatMap { lower in
            contentStorage.location(start, offsetBy: range.upperBound).flatMap { upper in NSTextRange(location: lower, end: upper) }
        }
    }

    // --- [LIFECYCLE]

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
        gutterView.textView = textView
        gutterView.unfold = { [weak controller = self] range in
            switch controller?.phase {
            case .ready(let current) where current.version == current.host.document.version:
                current.host.session.unfold(range)
                controller?.sync(current.host)
            default: break
            }
        }
        fallbackObserver = NotificationCenter.default.addObserver(forName: NSTextView.willSwitchToNSLayoutManagerNotification, object: textView, queue: nil) { _ in
            Logger(subsystem: "Interface", category: "Editor").error("NSTextView switched to TextKit 1")
        }

        textView.onFragmentLayout = { [weak self] range in self?.invalidatePendingRendering(in: range) }
        let refreshViewport: @MainActor () -> Void = { [weak self] in
            self?.settleViewport()
            self?.refreshGutter()
        }
        scrollView.onBoundsChange = refreshViewport
        textView.onViewportLayout = refreshViewport
        textView.onInputBoundary = { [weak controller = self] in
            switch controller {
            case let controller?:
                controller.editor?.session.hasActiveInput = controller.isEditingTransaction
                controller.publishNativeEdit(isTyping: true)
            case nil: break
            }
        }
        textView.onFocusChange = { [weak self] active in
            self?.refreshGutter()
            self?.editor?.document.endTyping()
            self?.editor?.onFocusChange?(active)
        }
        textView.onLineCommand = { [weak self] command in self?.perform(command) ?? false }
        textView.openLink = { [weak self] index in
            switch (self?.editor?.mode, self?.highlighting.markdownRuns.first { run in NSLocationInRange(index, run.range) }?.target) {
            case (.markdown(let configuration), let link?): return configuration.open?(link) ?? NSWorkspace.shared.open(link.url)
            default: return false
            }
        }
        textView.findCommand = { [weak self] action in self?.finding(action) }
        layoutManager.renderingAttributesValidator = { [weak self] _, fragment in MainActor.assumeIsolated { self?.validateRenderingAttributes(fragment) } }
    }

    func detach() {
        pendingEditor = nil
        (textView.hasMarkedText() ? textView : nil)?.unmarkText()
        (isRewriting ? textView.writingToolsCoordinator : nil)?.stopWritingTools()
        isRewriting = false
        publishNativeEdit()
        highlighting.detach()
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

    func sync(_ requested: EditorHost) {
        switch phase {
        case .unmounted, .ready: mount(requested)
        case .nativeInput(let current) where current.host.session !== requested.session:
            pendingEditor = requested
            (isRewriting ? textView.writingToolsCoordinator : nil)?.stopWritingTools()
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
        var nextConfiguration = requested.configuration
        nextConfiguration.isEditable = nextConfiguration.isEditable && requested.isEnabled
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
        switch previous?.host.session {
        case let session? where session === requested.session: break
        default:
            saveScroll()
            scrollView.restoreScroll(to: requested.session.scrollOrigin)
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
        textView.isIncrementalSearchingEnabled = requested.findQuery == nil
        textView.setAccessibilityPlaceholderValue(requested.prompt?.resolved(in: requested.locale))
        textView.setAccessibilityLabel(requested.title.resolved(in: requested.locale))
        gutterView.metrics = requested.editorMetrics
        gutterView.breakpoints = requested.breakpoints
        gutterView.canToggleBreakpoints = requested.isEnabled
        gutterView.diffMarkers = requested.diffMarkers
        let breakpointAction: NSAccessibilityCustomAction? =
            requested.isEnabled && requested.breakpoints != nil
            ? NSAccessibilityCustomAction(name: LocalizedStringResource("Toggle Breakpoint", bundle: .module).resolved(in: requested.locale)) { [weak controller = self] in
                controller.map { controller in
                    let line = controller.gutterView.lineIndex.lineIndex(atUTF16Offset: controller.textView.selectedRange().location)
                    return controller.gutterView.toggleBreakpoint(atLine: line)
                } ?? false
            } : nil
        let foldActions: [NSAccessibilityCustomAction] =
            incoming.content.isAttributed
            ? []
            : [
                NSAccessibilityCustomAction(name: LocalizedStringResource("Toggle Fold", bundle: .module).resolved(in: requested.locale)) { [weak controller = self] in
                    controller?.perform(.toggleFold) ?? false
                }
            ]
                + (presentation.position.folds.isEmpty
                    ? []
                    : [
                        NSAccessibilityCustomAction(name: LocalizedStringResource("Unfold All", bundle: .module).resolved(in: requested.locale)) { [weak controller = self] in
                            controller?.perform(.unfoldAll) ?? false
                        }
                    ])
        let actions = (breakpointAction.map { [$0] } ?? []) + foldActions
        textView.setAccessibilityCustomActions(actions.isEmpty ? nil : actions)
        nativeFolds = presentation.position.folds
        gutterView.folds = presentation.position.folds
        (themeChanged ? gutterView : nil)?.resolvedTheme = currentAppearance.resolved
        (configure ? applyConfiguration : nil)?()
        (storageChanged ? self : nil)?.syncTextStorage(for: incoming, from: previous?.version)
        (textChanged || modeChanged || ownerChanged || parkingChanged ? highlighting : nil)?.update(for: incoming, mode: requested.mode, isParked: parked) { [weak self] in
            self?.invalidateSyntax()
            self?.refreshMarkdownLayout()
        }
        let resetSelection = selectionChanged || storageChanged
        (resetSelection ? textView : nil)?.setSelectedRanges(ranges, affinity: presentation.position.affinity, stillSelecting: false)
        let updateTyping = resetSelection || configure || previous?.host.presentation.position.typing != presentation.position.typing
        (updateTyping ? syncTypingAttributes : nil)?(presentation.position.typing)
        (foldChanged || typographyChanged || modeChanged || ownerChanged ? layoutManager : nil)?.invalidateLayout(for: contentStorage.documentRange)
        let updateRendering = textChanged || fullRenderingInvalidation
        (updateRendering ? textView : nil)?.findInsertionPoint = find?.active.flatMap { range in
            (range.length == 0 ? gutterView.resolvedTheme : nil).map { theme in (range.location, NSColor(theme[.activeFindMatch].swiftUIColor)) }
        }
        let refreshRendering = fullRenderingInvalidation ? invalidateSyntax : flushPendingRenderingInViewport
        (updateRendering ? refreshRendering : nil)?()
        (updateRendering ? refreshMarkdownLayout : nil)?()
        (synchronization == .nativeEdit || metricsChanged ? scrollView : nil)?.refreshGutterWidth()
        let updateGutter = textChanged || selectionChanged || themeChanged || configChanged || foldChanged || parkingFlush.flushGutter || gutterChanged
        (updateGutter ? gutterView : nil)?.activeLineIndex = activeLine
        (updateGutter && !parking.isParked ? textView : nil)?.needsDisplay = true
        (updateGutter ? refreshGutter : nil)?()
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
            let codeFont =
                self.codeFont.flatMap { font in fontContext.map { context in font.resolve(in: context).ctFont as NSFont } } ?? .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            let font = sourceTypographicRules ? codeFont : bodyFont ?? .systemFont(ofSize: NSFont.systemFontSize)
            let metrics = mounted?.metrics ?? .standard
            textView.isEditable = configuration.isEditable
            let isAttributed = editor?.document.content.isAttributed == true
            textView.isRichText = isAttributed
            textView.assist(isAttributed ? TextAssistance() : configuration.assistance)
            textView.textContainerInset = metrics.textContainerInset
            textView.backgroundColor = NSColor(theme.canvas.swiftUIColor)
            textView.currentLineColor = configuration.highlightsCurrentLine ? NSColor(theme[.currentLine].swiftUIColor) : nil
            let foreground = NSColor(theme[.plain].swiftUIColor)
            textView.insertionPointColor = NSColor(theme[.insertionPoint].swiftUIColor)
            textView.selectedTextAttributes = [.backgroundColor: NSColor(theme[.selection].swiftUIColor)]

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

            gutterView.font = NSFont.monospacedDigitSystemFont(ofSize: max(10, codeFont.pointSize - 1), weight: .regular)
            gutterView.isRightToLeft = isRTL
            scrollView.isRightToLeft = isRTL
            let wraps = configuration.wrapsLines
            textView.isHorizontallyResizable = !wraps
            textView.autoresizingMask = wraps ? [.width] : []
            scrollView.hasHorizontalScroller = !wraps
            scrollView.leadingGutterView = configuration.showsLineNumbers ? gutterView : nil
            scrollView.refreshGutterWidth()
            scrollView.resizeDocument()
        case nil: break
        }
    }

    private func syncTextStorage(for document: EditorDocument, from previousVersion: EditorDocumentVersion?) {
        let applied = document.lastDelta.flatMap { delta -> EditorDocumentDelta? in
            switch (documentStorage, previousVersion) {
            case (let storage?, let previous?) where delta.from == previous && delta.to == document.version && delta.from.isSameLineage(as: delta.to):
                let attributed: AttributedString? =
                    switch document.content {
                    case .attributed(let text): text
                    case .source: nil
                    }
                @MainActor func apply() -> Bool { delta.edit.applyingIncrementally(to: storage, attributed: attributed, attributedRanges: delta.attributedRanges) }
                switch textView.textLayoutManager {
                case nil: return apply() ? delta : nil
                case .some:
                    var result: EditorDocumentDelta?
                    contentStorage.performEditingTransaction { result = apply() ? delta : nil }
                    return result
                }
            default: return nil
            }
        }
        switch applied {
        case let delta?:
            gutterView.lineIndex = document.lineIndex
            highlighting.shift(by: delta.edit, documentLength: gutterView.lineIndex.utf16Length)
            pendingRendering.insert(contentsOf: delta.lineEdit.affectedUTF16Range)
            scrollView.refreshGutterWidth()
        case nil:
            highlighting.clear()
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
            scrollView.refreshGutterWidth()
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

    private func saveScroll() { editor?.session.scrollOrigin = scrollView.scrollOrigin }

    private func settleViewport() { (updatePhase == nil && !isEditingTransaction && !parking.isParked ? scrollView : nil)?.settle(find: mounted?.find?.active) }

    private func refreshMarkdownLayout() {
        let restyled = isEditingTransaction || parking.isParked ? RangeSet() : highlighting.takeRestyled()
        let lines = gutterView.lineIndex.covering(restyled.ranges.map(NSRange.init)).ranges
        lines.compactMap { block in textRange(gutterView.lineIndex.lineStart(forLine: block.lowerBound)..<gutterView.lineIndex.lineRange(forLine: block.upperBound - 1).upperBound) }.forEach { range in
            layoutManager.invalidateLayout(for: range)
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
                case .code: codeFont ?? host.theme.typography.code
                case .markdown: host.theme.typography.body
                }
            let plain = gutterView.resolvedTheme.map { theme in NSColor(theme[.plain].swiftUIColor) } ?? .labelColor
            let whole = NSRange(location: 0, length: attributed.length)
            let paragraph = textView.defaultParagraphStyle ?? NSParagraphStyle.default
            switch host.document.content {
            case .source:
                attributed.addAttributes([.font: font.resolve(in: fontContext).ctFont as NSFont, .foregroundColor: plain, .paragraphStyle: paragraph], range: whole)
                let runs = highlighting.markdownRuns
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
                    switch run.role.flatMap({ role in gutterView.resolvedTheme.map { theme in NSColor(theme[role].swiftUIColor) } }) {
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

    // --- [RENDERING]

    private func invalidateSyntax() {
        pendingRendering = RangeSet(0..<gutterView.lineIndex.utf16Length)
        flushPendingRenderingInViewport()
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

    private func invalidatePendingRendering(in range: NSTextRange) {
        let ready = !pendingRendering.isEmpty && !isEditingTransaction && parking.requestRestyle()
        switch ready ? offsets(of: range) : nil {
        case let visible? where !pendingRendering.isDisjoint(RangeSet(visible)):
            pendingRendering.remove(contentsOf: visible)
            layoutManager.invalidateRenderingAttributes(for: range)
        default: break
        }
    }

    private func validateRenderingAttributes(_ fragment: NSTextLayoutFragment) {
        switch (offsets(of: fragment.rangeInElement), gutterView.resolvedTheme) {
        case (let visible?, let theme?):
            pendingRendering.remove(contentsOf: visible)
            layoutManager.setRenderingAttributes([:], for: fragment.rangeInElement)
            switch phase {
            case .nativeInput, .unmounted: break
            case .ready, .pendingEdit, .applyingPresentation, .publishingEdit:
                let spans = highlighting.spans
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
        let covered = upper > lower ? textRange(lower..<upper) : nil
        covered.map { covered in layoutManager.addRenderingAttribute(key, value: NSColor(color.swiftUIColor), for: covered) }
    }

    private func refreshGutter() { (parking.requestGutterRefresh() ? gutterView : nil)?.needsDisplay = true }

    // --- [FINDING]

    private func finding(_ action: NSTextFinder.Action) -> (@MainActor () -> Void)? {
        editor.flatMap { editor in
            editor.findBinding.flatMap { query -> (@MainActor () -> Void)? in
                let selected = (textView.string as NSString).substring(with: textView.selectedRange())
                switch action {
                case .showFindInterface, .showReplaceInterface: return editor.onFind
                case .nextMatch where !query.wrappedValue.matches.isEmpty: return { query.wrappedValue.step(by: 1) }
                case .previousMatch where !query.wrappedValue.matches.isEmpty: return { query.wrappedValue.step(by: -1) }
                case .setSearchString where !selected.isEmpty: return {
                        query.wrappedValue.pattern = selected
                        query.wrappedValue.sharePattern()
                    }
                default: return nil
                }
            }
        }
    }

    // --- [EDITING]

    private func isVerbatim(_ range: NSRange) -> Bool {
        let runs = highlighting.markdownRuns
        let start = runs.partitioningIndex { run in run.range.upperBound > range.location }
        return runs[start...].prefix { run in run.range.location < max(range.upperBound, range.location + 1) }.contains { run in run.intent.contains(.code) || run.target != nil }
    }

    func textView(_: NSTextView, shouldSetSpellingState value: Int, range: NSRange) -> Int { isVerbatim(range) ? 0 : value }

    func textView(_: NSTextView, writingToolsIgnoredRangesInEnclosingRange enclosing: NSRange) -> [NSValue] {
        highlighting.markdownRuns.filter { run in (run.intent.contains(.code) || run.target != nil) && NSIntersectionRange(run.range, enclosing).length > 0 }.map { run in NSValue(range: run.range) }
    }

    func textViewWritingToolsWillBegin(_: NSTextView) {
        isRewriting = true
        editor?.session.hasActiveInput = isEditingTransaction
    }

    func textViewWritingToolsDidEnd(_: NSTextView) {
        isRewriting = false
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
            scrollView.cancelRestoration()
            let source = storage.string as NSString
            let lineEdit = gutterView.lineIndex.update(text: source, editedRange: range, changeInLength: delta)
            nativeEdit = nativeEdit.recording(range: range, delta: delta)
            let replaced = NSRange(location: range.location, length: max(0, range.length - delta))
            let moved = nativeFolds.translated(by: delta, replacing: replaced)
            nativeFolds = gutterView.lineIndex.completeLineFolds(moved)
            let edit = EditorSourceEdit([.init(range: replaced, text: source.substring(with: range))])
            highlighting.shift(by: edit, documentLength: gutterView.lineIndex.utf16Length)
            pendingRendering.insert(contentsOf: lineEdit.affectedUTF16Range)
        default: break
        }
    }

    func textDidChange(_: Notification) {
        editor?.session.hasActiveInput = isEditingTransaction
        publishNativeEdit()
    }

    private func publishNativeEdit(isTyping: Bool = false) {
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
                    content, selection: position.selecting(ranges, in: content.string), in: current.session, at: installation.version, transactionID: transactionID, edit: edit, isTyping: isTyping)
                let published = document.version == installation.version ? nil : document.version
                published.map { version in
                    lastPublishedTransaction = (version, transactionID)
                    mounted?.version = version
                }
                let synchronization: Synchronization =
                    switch changes {
                    case .uncommitted: .nativeEdit
                    case .clean, .proposed: published == nil ? .presentation : .nativeEdit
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

    // --- [SELECTION]

    func textViewDidChangeSelection(_: Notification) {
        switch phase {
        case .ready(let installation):
            let current = installation.host
            switch current.document.version {
            case installation.version:
                let position = current.session.position.selecting(textView.selectedRanges.map(\.rangeValue), in: current.document.content.string, affinity: textView.selectionAffinity)
                (position == current.session.position ? nil : current.document)?.endTyping()
                current.session.position = position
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

    // --- [INPUT]

    func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline(_:)): continueLine(in: view)
        case #selector(NSResponder.insertTab(_:)) where view.selectedRanges.count > 1 || view.selectedRange().length > 0 || opening(in: view) != nil: perform(.indentLines)
        case #selector(NSResponder.insertTab(_:)): enter(configuration.indentation.unit(in: view.string), in: view)
        case #selector(NSResponder.insertBacktab(_:)): perform(.outdentLines)
        default: false
        }
    }

    private func enter(_ text: String, replacing range: NSRange? = nil, in view: NSTextView) -> Bool {
        let types = !view.isRichText && !view.hasMarkedText() && view.selectedRanges.count == 1
        (types ? view : nil)?.insertText(text, replacementRange: range ?? view.selectedRange())
        return types
    }

    private func opening(in view: NSTextView) -> (line: NSRange, text: MarkdownLineOpening)? {
        let caret = view.selectedRange().location
        let text = view.string as NSString
        let line = text.lineRange(for: NSRange(location: caret, length: 0))
        let isCode = highlighting.markdownRuns.contains { run in run.intent == .code && NSLocationInRange(line.location, run.range) }
        let opening = editor?.mode.usesSourceTypography == false && !isCode ? MarkdownLineOpening(text.substring(with: line)[...]) : nil
        return opening.flatMap { opening in caret >= line.location + opening.length ? (line, opening) : nil }
    }

    private func continueLine(in view: NSTextView) -> Bool {
        switch opening(in: view) {
        case (let line, let opening)? where opening.isEmpty: return enter("", replacing: NSRange(location: line.location, length: opening.length), in: view)
        case (_, let opening)?: return enter("\n" + opening.next, in: view)
        case nil:
            let caret = view.selectedRange().location
            let start = gutterView.lineIndex.lineStart(forLine: gutterView.lineIndex.lineIndex(atUTF16Offset: caret))
            let line = (view.string as NSString).substring(with: NSRange(start..<max(start, caret)))
            return enter(configuration.indentation.newline(after: line, in: view.string), in: view)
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
            current.session.perform(command, indentation: configuration.indentation, tabWidth: configuration.tabWidth)
            mount(current)
            return true
        default: return false
        }
    }

    func textView(_: NSTextView, clickedOnLink link: Any, at index: Int) -> Bool {
        switch (editor?.mode, link as? URL) {
        case (.markdown(let configuration), let url?):
            let target = highlighting.markdownRuns.first { run in NSLocationInRange(index, run.range) && run.target?.url == url }?.target ?? .document(url)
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

        var provider: CodeHighlighter.ID? {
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
    var findBinding: Binding<FindQuery>?
    var prompt: LocalizedStringResource?
    var breakpoints: Binding<Set<Int>>?
    var scrollToken: ScrollToken?
    var onFind: (@MainActor () -> Void)?
    var onSelectionChange: (@MainActor ([NSRange], [CodeLinePosition]) -> Void)?
    var onFocusChange: (@MainActor (Bool) -> Void)?

    @Environment(\.theme) var theme
    @Environment(\.editorMetrics) var editorMetrics
    @Environment(\.locale) var locale
    @Environment(\.layoutDirection) var layoutDirection
    @Environment(\.syntaxTheme) var syntaxTheme
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.resolvedFocusModality) var focusModality
    @Environment(\.renderActivity) var renderActivity
    @Environment(\.windowObserver) var windowObserver
    @Environment(\.isEnabled) var isEnabled
    @Environment(\.fontResolutionContext) var fontContext

    var document: EditorDocument { session.document }
    var appearance: Appearance { Appearance(syntax: syntaxTheme, palette: theme.colors, colorScheme: colorScheme, contrast: contrast) }

    func makeCoordinator() -> EditorTextController { EditorTextController() }

    func makeNSView(context: Context) -> EditorViewport {
        context.coordinator.sync(self)
        return context.coordinator.scrollView
    }

    func updateNSView(_: EditorViewport, context: Context) { context.coordinator.sync(self) }

    static func dismantleNSView(_: EditorViewport, coordinator: EditorTextController) { coordinator.detach() }
}
