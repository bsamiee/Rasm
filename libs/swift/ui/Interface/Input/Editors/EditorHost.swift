internal import Algorithms
internal import AppKit
internal import Color
public import Foundation
public import SwiftUI
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class EditorTextController: NSObject, NSTextViewDelegate, NSTextContentStorageDelegate, @preconcurrency NSTextStorageDelegate, NSViewToolTipOwner {
    private struct Mounted {
        let host: EditorHost
        var version: EditorDocumentVersion
        let find: FindQuery.Presentation?
    }

    private enum Phase {
        case unmounted
        case ready(Mounted)
        case nativeInput(Mounted)
        case pendingEdit(Mounted)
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

        func edit(in text: NSString) -> EditorSourceEdit? {
            switch self {
            case .uncommitted(let proposed?, let envelope, let count)
            where count > 1 && proposed.changeCount == count && proposed.totalUTF16Delta == envelope.newEnd - envelope.oldEnd && proposed.matchesInsertedSlices(in: text): proposed
            case .uncommitted(_, let envelope, _) where envelope.start >= 0 && envelope.oldEnd >= envelope.start && envelope.newEnd >= envelope.start && envelope.newEnd <= text.length:
                EditorSourceEdit([.init(range: NSRange(envelope.start..<envelope.oldEnd), text: text.substring(with: NSRange(envelope.start..<envelope.newEnd)))])
            case .clean, .proposed, .uncommitted: nil
            }
        }
    }

    let scrollView: EditorViewport
    private let contentStorage: NSTextContentStorage
    private let layoutManager: NSTextLayoutManager
    private let gutterView: CodeLineGutterView

    private var mounted: Mounted?
    private var pendingEditor: EditorHost?
    private var updatePhase: Phase?
    private var nativeEdit = NativeEdit.clean
    private var isRewriting = false
    private var nativeFolds = Set<Range<Int>>()
    private var toolTips: [(view: NSView, tag: NSView.ToolTipTag)] = []
    private let rotors = EditorRotors()
    private let highlighting = EditorHighlighting()
    private var pendingRendering = RangeSet<Int>()
    private var revealed = RangeSet<Int>()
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

    private var configuration: CodeEditorConfiguration { editor?.activeConfiguration ?? CodeEditorConfiguration() }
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
            self?.scrollView.settleOverscroll()
            self?.gutterView.needsDisplay = true
            self?.refreshToolTips()
        }
        scrollView.onBoundsChange = refreshViewport
        textView.onViewportLayout = refreshViewport
        textView.onInputBoundary = { [weak controller = self] in
            switch controller {
            case let controller?:
                controller.editor?.session.hasActiveInput = controller.isEditingTransaction
                controller.publishNativeEdit(isTyping: controller.textView.actionName == nil)
            case nil: break
            }
        }
        textView.onFocusChange = { [weak self] in self?.editor?.document.endTyping() }
        textView.onAssistance = { [weak self] chosen in self?.editor?.behavior.assistance?.wrappedValue = chosen }
        rotors.textView = textView
        rotors.landmarks = { [weak self] kind in self?.landmarks(kind) ?? [] }
        textView.rotors = { [weak self] in self.map { controller in controller.rotors.offered(in: controller.editor?.locale ?? .current) } ?? [] }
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
        scrollView.attachToken(nil)
        saveScroll()
        editor?.session.hasActiveInput = false
        mounted = nil
        nativeEdit = .clean
        gutterView.breakpoints = nil
        gutterView.marks = nil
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

    private func mount(_ requested: EditorHost) {
        let document = requested.document
        let presentation = requested.session.presentation
        let position = presentation.position
        let previous = mounted
        let switches = previous?.host.session !== requested.session
        let restyles = switches || previous?.host.look != requested.look
        let refolds = nativeFolds != position.folds
        let find = requested.findQuery?.wrappedValue.presentation(in: document.text, selections: position.selections)
        (switches ? self : nil)?.saveScroll()
        (switches ? scrollView : nil)?.restoreScroll(to: requested.session.scrollPosition)
        pendingEditor = nil
        updatePhase = .applyingPresentation
        mounted = Mounted(host: requested, version: document.version, find: find)
        nativeEdit = .clean

        connect(requested, presentation: presentation)
        (restyles ? applyConfiguration : nil)?()
        (previous?.version == document.version ? nil : self)?.syncTextStorage(for: document, from: previous?.version)
        highlighting.stylesSpans = !requested.appearance.traits.isEmpty
        highlighting.update(for: document, mode: requested.mode, isParked: requested.isSuspended) { [weak self] in
            self?.invalidateSyntax()
            self?.refreshMarkdownLayout()
        }
        let ranges = position.selections.map { range in NSValue(range: range) }
        (textView.selectedRanges == ranges && textView.selectionAffinity == position.affinity ? nil : textView)?.setSelectedRanges(ranges, affinity: position.affinity, stillSelecting: false)
        (refolds || restyles ? layoutManager : nil)?.invalidateLayout(for: contentStorage.documentRange)
        let recolors = refolds || restyles || previous?.find != find || previous?.host.presentation.diagnostics != presentation.diagnostics
        let recolor = recolors ? invalidateSyntax : flushPendingRenderingInViewport
        recolor()
        refreshMarkdownLayout()
        scrollView.refreshGutterWidth()
        showActiveLine()
        textView.findInsertionPoint = find?.active.flatMap { range in
            (range.length == 0 ? gutterView.resolvedTheme : nil).map { theme in EditorTextView.InsertionPoint(location: range.location, color: NSColor(theme[.activeFindMatch].swiftUIColor)) }
        }
        requested.session.takeReveal().map(reveal)
        updatePhase = nil
        settleViewport()
        refreshToolTips()
        scrollView.attachToken(requested.scrollToken)
        pendingEditor.take().map(sync)
    }

    private func connect(_ requested: EditorHost, presentation: EditorSession.Presentation) {
        let (document, behavior, locale) = (requested.document, requested.behavior, requested.locale)
        scrollView.motionScale = requested.theme.motion
        scrollView.height = behavior.height
        scrollView.overscroll = behavior.overscroll
        textView.documentUndoManager = document.undoManager
        textView.focusRingType = requested.focusModality != .pointer ? .exterior : .none
        textView.usesFindBar = requested.findQuery == nil
        textView.isIncrementalSearchingEnabled = requested.findQuery == nil
        textView.prompt = requested.prompt?.resolved(in: locale)
        textView.completionTriggers = behavior.completionTriggers
        textView.readers = requested.mode.readers + (behavior.files.map(EditorTextView.PasteboardReader.files) ?? [])
        textView.writers = requested.mode.writers
        textView.setAccessibilityPlaceholderValue(textView.prompt)
        textView.setAccessibilityLabel(requested.title.resolved(in: locale))
        textView.assist(behavior.assistance?.wrappedValue ?? configuration.assistance)
        gutterView.metrics = requested.editorMetrics
        gutterView.breakpoints = requested.breakpoints
        gutterView.canToggleBreakpoints = requested.isEnabled
        gutterView.diffMarkers = requested.diffMarkers
        let colors = requested.theme.colors
        gutterView.marks = behavior.gutter.map { marks in { line in marks(line).map { mark in (mark, NSColor(colors[mark.role].swiftUIColor)) } } }
        gutterView.diagnostics = presentation.diagnostics
        gutterView.folds = presentation.position.folds
        nativeFolds = presentation.position.folds
        let actions: [(title: LocalizedStringResource, isOffered: Bool, act: @MainActor (EditorTextController) -> Bool)] = [
            (LocalizedStringResource("Toggle Breakpoint", bundle: .module), requested.isEnabled && requested.breakpoints != nil, { $0.toggleBreakpoint() }),
            (LocalizedStringResource("Toggle Fold", bundle: .module), true, { $0.perform(.toggleFold) }),
            (LocalizedStringResource("Unfold All", bundle: .module), !presentation.position.folds.isEmpty, { $0.perform(.unfoldAll) }),
            (LocalizedStringResource("Next Problem", bundle: .module), !presentation.diagnostics.isEmpty, { $0.perform(.nextProblem) }),
            (LocalizedStringResource("Previous Problem", bundle: .module), !presentation.diagnostics.isEmpty, { $0.perform(.previousProblem) })
        ]
        textView.setAccessibilityCustomActions(
            actions.filter(\.isOffered).map { action in
                NSAccessibilityCustomAction(name: action.title.resolved(in: locale)) { [weak self] in self.map { controller in action.act(controller) } ?? false }
            })
    }

    private func toggleBreakpoint() -> Bool { gutterView.toggleBreakpoint(atLine: gutterView.lineIndex.lineIndex(atUTF16Offset: textView.selectedRange().location)) }

    private func reveal(_ range: NSRange) {
        scrollView.reveal(range)
        let messages = diagnostics(at: range.location).map(\.message)
        (messages.isEmpty ? nil : messages.joined(separator: "\n")).map { message in AccessibilityNotification.Announcement(message).post() }
    }

    private func applyConfiguration() {
        switch editor {
        case let host?:
            let look = host.look
            let theme = look.appearance.resolved
            let codeFont = (self.codeFont ?? look.typography.code).resolve(in: look.fontContext).ctFont as NSFont
            let font = host.mode.usesSourceTypography ? codeFont : look.typography.body.resolve(in: look.fontContext).ctFont as NSFont
            gutterView.resolvedTheme = theme
            textView.isEditable = configuration.isEditable
            textView.isRichText = false
            textView.textContainerInset = look.metrics.textContainerInset
            textView.backgroundColor = NSColor(theme[.codeCanvas].swiftUIColor)
            textView.currentLineColor = configuration.highlightsCurrentLine ? NSColor(theme[.currentLine].swiftUIColor) : nil
            textView.insertionPointColor = NSColor(theme[.insertionPoint].swiftUIColor)
            textView.promptColor = NSColor(theme[.comment].swiftUIColor)
            textView.selectedTextAttributes = [.backgroundColor: NSColor(theme[.selection].swiftUIColor)]

            let isRTL = (configuration.writingDirection ?? look.layoutDirection) == .rightToLeft
            let paragraph = NSMutableParagraphStyle()
            paragraph.baseWritingDirection = isRTL ? .rightToLeft : configuration.writingDirection == .leftToRight ? .leftToRight : .natural
            paragraph.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: font]).width * CGFloat(configuration.tabWidth)
            paragraph.tabStops = []
            textView.baseWritingDirection = paragraph.baseWritingDirection
            textView.defaultParagraphStyle = paragraph
            textView.typingAttributes = [.font: font, .foregroundColor: NSColor(theme[.plain].swiftUIColor), .paragraphStyle: paragraph]

            gutterView.font = NSFont.monospacedDigitSystemFont(ofSize: max(10, codeFont.pointSize - 1), weight: .regular)
            gutterView.isRightToLeft = isRTL
            scrollView.isRightToLeft = isRTL
            let wraps = configuration.wrapsLines
            textView.isHorizontallyResizable = !wraps
            textView.autoresizingMask = wraps ? [.width] : []
            scrollView.hasHorizontalScroller = !wraps
            scrollView.leadingGutterView = configuration.showsLineNumbers ? gutterView : nil
            scrollView.resizeDocument()
        case nil: break
        }
    }

    private func syncTextStorage(for document: EditorDocument, from previous: EditorDocumentVersion?) {
        let delta = document.lastDelta.flatMap { delta in delta.from == previous && delta.to == document.version ? delta : nil }
        var isApplied = false
        let change = { [documentStorage] in
            isApplied = documentStorage.flatMap { storage in delta.map { delta in delta.edit.apply(to: storage) && storage.mutableString.isEqual(to: document.text) } } ?? false
            (isApplied ? nil : documentStorage)?.setAttributedString(NSAttributedString(string: document.text))
        }
        let perform = textView.textLayoutManager == nil ? { edit in edit() } : contentStorage.performEditingTransaction
        perform(change)
        gutterView.lineIndex = document.lineIndex
        switch delta {
        case let delta? where isApplied:
            highlighting.shift(by: delta.edit, documentLength: gutterView.lineIndex.utf16Length)
            pendingRendering.insert(contentsOf: gutterView.lineIndex.wholeLines(delta.edit.insertedSpan))
        case .some, nil:
            highlighting.clear()
            pendingRendering = RangeSet(0..<gutterView.lineIndex.utf16Length)
        }
    }

    // --- [LAYOUT]

    private func saveScroll() { editor?.session.scrollPosition = scrollView.scrollPosition }

    private func settleViewport() { (updatePhase == nil && !isEditingTransaction ? scrollView : nil)?.settle(find: mounted?.find?.active) }

    private func refreshMarkdownLayout() {
        let restyled = isEditingTransaction ? RangeSet() : highlighting.takeRestyled()
        let lines = gutterView.lineIndex.covering(restyled.ranges.map(NSRange.init)).ranges
        lines.compactMap { block in textRange(gutterView.lineIndex.lineStart(forLine: block.lowerBound)..<gutterView.lineIndex.lineRange(forLine: block.upperBound - 1).upperBound) }.forEach { range in
            layoutManager.invalidateLayout(for: range)
        }
    }

    func textContentManager(_: NSTextContentManager, shouldEnumerate element: NSTextElement, options _: NSTextContentManager.EnumerationOptions) -> Bool {
        element.elementRange.flatMap(offsets).map { range in !nativeFolds.contains { fold in fold.lowerBound <= range.lowerBound && fold.upperBound >= range.upperBound } } ?? true
    }

    func textContentStorage(_ content: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        switch (editor, content.textStorage, gutterView.resolvedTheme) {
        case (let host?, let storage?, let theme?) where range.upperBound <= storage.length:
            let attributed = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
            let font = host.mode.usesSourceTypography ? codeFont ?? host.theme.typography.code : host.theme.typography.body
            let whole = NSRange(location: 0, length: attributed.length)
            attributed.addAttributes(
                [
                    .font: font.resolve(in: host.fontContext).ctFont as NSFont, .foregroundColor: NSColor(theme[.plain].swiftUIColor),
                    .paragraphStyle: textView.defaultParagraphStyle ?? NSParagraphStyle.default
                ], range: whole)
            let runs = highlighting.markdownRuns
            let start = runs.partitioningIndex { run in run.range.upperBound > range.location }
            runs[start...].prefix { run in run.range.location < range.upperBound }.forEach { run in
                let shared = NSIntersectionRange(range, run.range)
                let header = run.level.map { level in host.theme.typography.font(for: [Typography.Role.title, .title2, .title3, .headline][min(max(1, level), 4) - 1]) }
                let struck: [NSAttributedString.Key: Any] = run.intent.contains(.strikethrough) ? [.strikethroughStyle: NSUnderlineStyle.single.rawValue] : [:]
                let link: [NSAttributedString.Key: Any] = run.target.map { target in [.link: target.url] } ?? [:]
                let color: [NSAttributedString.Key: Any] = run.role.map { role in [.foregroundColor: NSColor(theme[role].swiftUIColor)] } ?? [:]
                let styled: [NSAttributedString.Key: Any] = [.font: (header ?? font).formatted(run.intent).resolve(in: host.fontContext).ctFont as NSFont]
                attributed.addAttributes(
                    [struck, link, color].reduce(styled) { all, next in all.merging(next) { _, new in new } }, range: NSRange(location: shared.location - range.location, length: shared.length))
            }
            switch host.mode {
            case .markdown(let markdown):
                let isRevealed = textView.selectedRanges.map(\.rangeValue).contains { caret in caret.location <= range.upperBound && caret.upperBound >= range.location }
                markdown.marks.apply(to: attributed, at: range, runs: runs, isRevealed: isRevealed, dimmed: NSColor(theme[.punctuation].swiftUIColor))
            case .code: ()
            }
            host.appearance.traits.apply(to: attributed, at: range, spans: highlighting.spans, font: font, in: host.fontContext)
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
        let visible = pendingRendering.isEmpty || isEditingTransaction ? nil : textView.textLayoutManager?.textViewportLayoutController.viewportRange
        visible.map(invalidatePendingRendering)
        (visible == nil ? nil : textView)?.needsDisplay = true
    }

    private func invalidatePendingRendering(in range: NSTextRange) {
        switch offsets(of: range) {
        case let visible? where !isEditingTransaction && !pendingRendering.isDisjoint(RangeSet(visible)):
            pendingRendering.remove(contentsOf: visible)
            layoutManager.invalidateRenderingAttributes(for: range)
        case .some, nil: ()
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
                    addRenderingAttributes([.foregroundColor: NSColor(theme[span.role].swiftUIColor)], range: span.range, within: visible)
                }
                gutterView.diagnostics.forEach { diagnostic in
                    let line = NSUnderlineStyle([.thick, .patternDot]).rawValue
                    addRenderingAttributes([.underlineStyle: line, .underlineColor: NSColor(diagnostic.severity.color(in: theme).swiftUIColor)], range: diagnostic.range, within: visible)
                }
                switch mounted?.find {
                case let find?:
                    let matchStart = find.matches.partitioningIndex { range in range.upperBound > visible.lowerBound }
                    find.matches[matchStart...].prefix { range in range.location < visible.upperBound }.forEach { range in
                        addRenderingAttributes([.backgroundColor: NSColor(theme[range == find.active ? .activeFindMatch : .findMatch].swiftUIColor)], range: range, within: visible)
                    }
                case nil: break
                }
            }
        default: break
        }
    }

    private func addRenderingAttributes(_ attributes: [NSAttributedString.Key: Any], range: NSRange, within fragment: Range<Int>) {
        let lower = max(range.location, fragment.lowerBound)
        let upper = min(range.upperBound, fragment.upperBound)
        let covered = upper > lower ? textRange(lower..<upper) : nil
        covered.map { covered in attributes.forEach { key, value in layoutManager.addRenderingAttribute(key, value: value, for: covered) } }
    }

    private func showActiveLine() {
        textView.activeLineIndex = activeLine
        gutterView.activeLineIndex = activeLine
    }

    // --- [LANDMARKS]

    private func diagnostics(at offset: Int) -> [CodeDiagnostic] { gutterView.diagnostics.filter { diagnostic in NSLocationInRange(offset, diagnostic.range) || diagnostic.range.location == offset } }

    private func landmarks(_ kind: EditorLandmark.Kind) -> [EditorLandmark] {
        let lines = gutterView.lineIndex
        switch kind {
        case .matches: return mounted?.find?.matches.map { range in EditorLandmark(range: range) } ?? []
        case .problems:
            return gutterView.diagnostics.sorted { first, next in first.range.location < next.range.location }.map { problem in EditorLandmark(range: problem.range, label: problem.message) }
        case .breakpoints: return gutterView.breakpointLines.sorted().map { line in EditorLandmark(range: lines.lineRange(forLine: line - 1)) }
        case .changes:
            return gutterView.diffMarkers.sorted { first, next in first.key < next.key }.map { line, marker in
                EditorLandmark(range: lines.lineRange(forLine: line - 1), label: marker.label.resolved(in: editor?.locale ?? .current))
            }
        case .marks:
            let locale = editor?.locale ?? .current
            return (gutterView.marks == nil ? 0..<0 : 0..<lines.lineCount).flatMap { line -> [EditorLandmark] in
                gutterView.marks?(line + 1).compactMap { entry in entry.mark.label.map { label in EditorLandmark(range: lines.lineRange(forLine: line), label: label.resolved(in: locale)) } } ?? []
            }
        case .folds:
            return nativeFolds.sorted { first, next in first.lowerBound < next.lowerBound }.map { fold in
                EditorLandmark(range: lines.lineRange(forLine: lines.lineIndex(atUTF16Offset: fold.lowerBound) - 1))
            }
        case .headings:
            return highlighting.markdownRuns.filter { run in run.level != nil }.uniqued { run in lines.lineIndex(atUTF16Offset: run.range.location) }.map { run in
                EditorLandmark(range: lines.lineRange(forLine: lines.lineIndex(atUTF16Offset: run.range.location)))
            }
        }
    }

    private func refreshToolTips() {
        toolTips.forEach { view, tag in view.removeToolTip(tag) }
        let hasProblems = !gutterView.diagnostics.isEmpty
        let explained: [(view: NSView, isExplained: Bool)] = [(textView, hasProblems), (gutterView, hasProblems || gutterView.marks != nil)]
        let views: [NSView] = explained.filter(\.isExplained).map(\.view)
        toolTips = views.map { view in (view, unsafe view.addToolTip(view.visibleRect, owner: self, userData: nil)) }
    }

    func view(_ view: NSView, stringForToolTip _: NSView.ToolTipTag, point: NSPoint, userData _: UnsafeMutableRawPointer?) -> String {
        let line = view === gutterView ? gutterView.line(at: point) : nil
        let found = line.map { line in gutterView.diagnostics.filter { diagnostic in gutterView.lineIndex.lineIndex(atUTF16Offset: diagnostic.range.location) == line } }
        let problems: [String] = (found ?? (view === textView ? diagnostics(at: textView.characterIndexForInsertion(at: point)) : [])).map(\.message)
        let locale = editor?.locale ?? .current
        let marked: [String] = line.flatMap { line in gutterView.marks?(line + 1) }?.compactMap { entry in entry.mark.label?.resolved(in: locale) } ?? []
        return [problems, marked].flatMap(\.self).joined(separator: "\n")
    }

    func textView(_ view: NSTextView, completions words: [String], forPartialWordRange range: NSRange, indexOfSelectedItem _: UnsafeMutablePointer<Int>?) -> [String] {
        editor?.behavior.completions?((view.string as NSString).substring(with: range), view.string, range.location) ?? words
    }

    // --- [FINDING]

    private func finding(_ action: NSTextFinder.Action) -> (@MainActor () -> Void)? {
        editor.flatMap { editor in
            editor.findQuery.flatMap { query -> (@MainActor () -> Void)? in
                let selected = (textView.string as NSString).substring(with: textView.selectedRange())
                switch action {
                case .showFindInterface, .showReplaceInterface: return editor.onFind
                case .nextMatch where !query.wrappedValue.matches.isEmpty: return { query.wrappedValue.step(by: 1) }
                case .previousMatch where !query.wrappedValue.matches.isEmpty: return { query.wrappedValue.step(by: -1) }
                case .setSearchString where !selected.isEmpty:
                    return {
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
        textView.isBlank = storage.length == 0
        switch (phase, editedMask.intersection(.editedCharacters)) {
        case (.ready, .editedCharacters), (.nativeInput, .editedCharacters), (.pendingEdit, .editedCharacters):
            scrollView.cancelRestoration()
            let source = storage.mutableString
            gutterView.lineIndex.update(text: source, editedRange: range, changeInLength: delta)
            nativeEdit = nativeEdit.recording(range: range, delta: delta)
            let replaced = NSRange(location: range.location, length: max(0, range.length - delta))
            let moved = nativeFolds.translated(by: delta, replacing: replaced)
            nativeFolds = gutterView.lineIndex.completeLineFolds(moved)
            let edit = EditorSourceEdit([.init(range: replaced, text: source.substring(with: range))])
            highlighting.shift(by: edit, documentLength: gutterView.lineIndex.utf16Length)
            pendingRendering.insert(contentsOf: gutterView.lineIndex.wholeLines(range.lowerBound..<range.upperBound))
        default: break
        }
    }

    func textDidChange(_: Notification) {
        editor?.session.hasActiveInput = isEditingTransaction
        publishNativeEdit()
    }

    private func publishNativeEdit(isTyping: Bool = false) {
        switch phase {
        case .ready(let current), .pendingEdit(let current):
            let (session, document) = (current.host.session, current.host.document)
            let changes = exchange(&nativeEdit, with: .clean)
            let ranges = textView.selectedRanges.map(\.rangeValue)
            updatePhase = .publishingEdit
            switch (document.version == current.version, changes) {
            case (true, .uncommitted):
                let text = textView.string
                let position = EditorSession.Position(selections: ranges, folds: nativeFolds, affinity: textView.selectionAffinity).selecting(ranges, in: text)
                document.commit(
                    text, edit: changes.edit(in: text as NSString), selection: position, in: session, at: current.version, actionName: textView.actionName.map { name in String(localized: name) },
                    isTyping: isTyping, lines: gutterView.lineIndex)
                mounted?.version = document.version
            case (true, .clean), (true, .proposed): session.position = session.position.selecting(ranges, in: document.text, affinity: textView.selectionAffinity)
            case (false, _): ()
            }
            updatePhase = nil
            mount(pendingEditor.take() ?? current.host)
        case .unmounted, .nativeInput, .applyingPresentation, .publishingEdit: break
        }
    }

    // --- [SELECTION]

    func textViewDidChangeSelection(_: Notification) {
        switch phase {
        case .ready(let current) where current.host.document.version == current.version:
            let session = current.host.session
            let position = session.position.selecting(textView.selectedRanges.map(\.rangeValue), in: session.document.text, affinity: textView.selectionAffinity)
            (position == session.position ? nil : session.document)?.endTyping()
            session.position = position
            showActiveLine()
        case .ready, .unmounted, .nativeInput, .pendingEdit, .applyingPresentation, .publishingEdit: break
        }
        textView.assistsInPlace = !isVerbatim(textView.selectedRange())
        revealMarks()
    }

    private func revealMarks() {
        let lines = gutterView.lineIndex
        let selected = lines.covering(textView.selectedRanges.map(\.rangeValue))
        let changed = exchange(&revealed, with: selected).symmetricDifference(selected)
        let hides = editor?.mode.hidesMarks == true && !isEditingTransaction
        let shown: RangeSet<Int> = hides ? changed : RangeSet()
        shown.ranges.filter { block in block.upperBound <= lines.lineCount }.forEach { block in
            let (start, end): (Int, Int) = (lines.lineStart(forLine: block.lowerBound), lines.lineRange(forLine: block.upperBound - 1).upperBound)
            textRange(start..<end).map { range in layoutManager.invalidateLayout(for: range) }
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
            case .toggleFold, .unfoldAll, .nextProblem, .previousProblem: false
            }
        switch phase {
        case .ready(let installation) where (!mutatesText || configuration.isEditable) && installation.version == installation.host.document.version:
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
        let palette: Palette
        let traits: [SyntaxRole: InlinePresentationIntent]
        let colorScheme: ColorScheme
        let contrast: ColorSchemeContrast

        var resolved: ResolvedPalette { palette.resolved(for: colorScheme, contrast: contrast) }
    }

    struct Look: Equatable {
        let appearance: Appearance
        let mode: Mode
        let configuration: CodeEditorConfiguration
        let layoutDirection: LayoutDirection
        let metrics: EditorMetrics
        let typography: Typography
        let fontContext: Font.Context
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

        var hidesMarks: Bool {
            switch self {
            case .code: false
            case .markdown(let configuration): configuration.marks == .hidden
            }
        }

        @MainActor var readers: [EditorTextView.PasteboardReader] {
            switch self {
            case .code: []
            case .markdown: [.init(type: .html, otherwise: .string) { board in board.string(forType: .html).flatMap(HTMLNode.markdown) }]
            }
        }

        @MainActor var writers: [(type: NSPasteboard.PasteboardType, text: @MainActor (String) -> String?)] {
            switch self {
            case .code: []
            case .markdown: [(.html, { text in MarkdownNode.html(of: text) })]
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
    var findQuery: Binding<FindQuery>?
    var prompt: LocalizedStringResource?
    var breakpoints: Binding<Set<Int>>?
    var scrollToken: ScrollToken?
    var onFind: (@MainActor () -> Void)?

    @Environment(\.theme) var theme
    @Environment(\.editorMetrics) var editorMetrics
    @Environment(\.locale) var locale
    @Environment(\.layoutDirection) var layoutDirection
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.resolvedFocusModality) var focusModality
    @Environment(\.renderActivity) var renderActivity
    @Environment(\.windowObserver) var windowObserver
    @Environment(\.isEnabled) var isEnabled
    @Environment(\.fontResolutionContext) var fontContext
    @Environment(\.editorBehavior) var behavior

    var document: EditorDocument { session.document }
    var appearance: Appearance { Appearance(palette: theme.colors, traits: theme.codeTraits, colorScheme: colorScheme, contrast: contrast) }

    var isSuspended: Bool { renderActivity == .paused || windowObserver.map { observer in observer.windowNumber != 0 && observer.isOccluded } ?? false }

    var activeConfiguration: CodeEditorConfiguration {
        var active = configuration
        active.isEditable = active.isEditable && isEnabled
        return active
    }

    var look: Look {
        Look(appearance: appearance, mode: mode, configuration: activeConfiguration, layoutDirection: layoutDirection, metrics: editorMetrics, typography: theme.typography, fontContext: fontContext)
    }

    func makeCoordinator() -> EditorTextController { EditorTextController() }

    func makeNSView(context: Context) -> EditorViewport {
        context.coordinator.sync(self)
        return context.coordinator.scrollView
    }

    func updateNSView(_: EditorViewport, context: Context) { context.coordinator.sync(self) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: EditorViewport, context _: Context) -> CGSize? {
        switch behavior.height {
        case .fills: return nil
        case .fits(let limits):
            let width = proposal.width.flatMap { width in width.isFinite && width > 0 ? width : nil } ?? nsView.bounds.width
            return CGSize(width: width, height: min(max(nsView.height(fitting: width, limit: limits.upperBound), limits.lowerBound), limits.upperBound))
        }
    }

    static func dismantleNSView(_: EditorViewport, coordinator: EditorTextController) { coordinator.detach() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CodeDiffMarker {
    fileprivate var label: LocalizedStringResource {
        switch self {
        case .addition: LocalizedStringResource("Added", bundle: .module)
        case .removal: LocalizedStringResource("Removed", bundle: .module)
        case .modification: LocalizedStringResource("Changed", bundle: .module)
        }
    }
}

extension EditorTextView.PasteboardReader {
    fileprivate static func files(_ text: @escaping @MainActor ([URL]) -> String?) -> [Self] {
        let images = [(NSPasteboard.PasteboardType.png, "png"), (.tiff, "tiff")].map { type, suffix in
            Self(type: type, isLast: true) { board in board.data(forType: type).flatMap { data in data.storedImage(as: suffix) }.flatMap { url in text([url]) } }
        }
        return [Self(type: .fileURL, otherwise: .string) { board in text(board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []) }] + images
    }
}

extension Data {
    fileprivate func storedImage(as suffix: String) -> URL? {
        let stored = Result {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: home, create: true)
            let url = folder.appending(path: "Image.\(suffix)")
            try write(to: url)
            return url
        }
        switch stored {
        case .success(let url): return url
        case .failure(let failure):
            Logger(subsystem: "Interface", category: "Editor").error("A pasted image could not be stored: \(failure)")
            return nil
        }
    }
}
