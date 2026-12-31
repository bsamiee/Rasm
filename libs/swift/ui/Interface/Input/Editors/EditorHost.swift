internal import Algorithms
internal import AppKit
internal import Color
internal import ColorUI
private import Encoding
internal import Foundation
private import Logging
internal import SwiftUI

// --- [VALUES] --------------------------------------------------------------------------

private let editorLogger = Logger(label: String(reflecting: EditorTextController.self))

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class EditorTextController: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate, NSViewToolTipOwner {
    private struct Mounted {
        let host: EditorHost
        var version: EditorDocumentVersion
    }

    private struct NativeEdit {
        private var proposal: (edit: EditorSourceEdit, result: String)?
        private(set) var recorded: EditorSourceEdit?

        mutating func propose(_ ranges: [NSRange], _ texts: [String]?, in text: NSString) {
            proposal = texts.flatMap { texts in EditorSourceEdit.proposed(ranges, texts, in: text.length) }.map { edit in (edit, edit.replacement(in: text)) }
        }

        mutating func record(_ range: NSRange, changeInLength delta: Int, in text: NSString) -> EditorSourceEdit {
            let stated = proposal.flatMap { edit, result in
                let inserted = NSRange(location: edit.span.location, length: result.utf16.count)
                return edit.lengthChange == delta && NSUnionRange(range, inserted) == range && text.substring(with: inserted).hasSameBytes(as: result) ? edit : nil
            }
            let edit = stated ?? EditorSourceEdit([.init(range: NSRange(location: range.location, length: range.length - delta), text: text.substring(with: range))])
            (proposal, recorded) = (nil, recorded?.followed(by: edit) ?? edit)
            return edit
        }
    }

    private enum Phase {
        case unmounted
        case ready
        case nativeInput
        case pendingEdit
        case updating
        case closed
    }

    let scrollView: EditorViewport
    private let rendering: EditorRendering
    private let gutterView: CodeLineGutterView
    private let rotors = EditorRotors()
    private var mounted: Mounted?
    private var waiting: EditorHost?
    private var stage: Phase?
    private var native = NativeEdit()

    override init() {
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        rendering = EditorRendering(container: container)
        scrollView = EditorViewport(textContainer: container)
        gutterView = CodeLineGutterView(rendering)
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(reportFallback), name: NSTextView.willSwitchToNSLayoutManagerNotification, object: textView)
        rendering.textView = textView
        rendering.content.textStorage?.delegate = self
        textView.controller = self
        textView.delegate = self
        textView.allowsUndo = false
        textView.importsGraphics = false
        textView.isRichText = false
        textView.drawsBackground = true
        textView.usesAdaptiveColorMappingForDarkAppearance = false
        textView.minSize = .zero
        textView.maxSize = container.size
        textView.isVerticallyResizable = true
        rotors.controller = self
    }

    var textView: EditorTextView { scrollView.textView }
    private var editor: EditorHost? { mounted?.host }
    private var configuration: CodeEditorConfiguration { rendering.look?.configuration ?? CodeEditorConfiguration() }
    private var source: NSString { rendering.storage?.mutableString ?? "" }
    private var isCurrent: Bool { mounted.map { mounted in mounted.version == mounted.host.document.version } ?? false }

    private var phase: Phase {
        let input: Phase = textView.holdsInput ? .nativeInput : native.recorded == nil ? .ready : .pendingEdit
        return stage ?? (mounted == nil ? .unmounted : input)
    }

    @objc private func reportFallback() { editorLogger.error("NSTextView switched to TextKit 1") }

    // --- [SYNCHRONIZATION]

    func sync(_ requested: EditorHost) {
        switch phase {
        case .unmounted, .ready: mount(requested)
        case .nativeInput where editor?.session !== requested.session:
            waiting = requested
            textView.endInput()
        case .nativeInput, .pendingEdit, .updating: waiting = requested
        case .closed: ()
        }
    }

    private func mount(_ requested: EditorHost) {
        let (session, document, previous) = (requested.session, requested.document, mounted)
        let isKept = previous?.host.session === session
        switch previous {
        case let previous? where isKept && previous.version.isSameLineage(as: document.version): ()
        case .some where isKept: scrollView.destination = EditorViewport.Destination()
        case .some, nil:
            previous.map(saveScroll)
            scrollView.begin(at: session.scrollPosition ?? .top)
        }
        (waiting, stage, native) = (nil, .updating, NativeEdit())
        mounted = Mounted(host: requested, version: document.version)
        connect(requested, isKept: isKept)
        rendering.display(requested, from: previous?.version).map(restyle)
        textView.install(session.position.selections)
        textView.findMark = rendering.find?.active.flatMap { range in range.length == 0 ? .init(range: range, color: requested.appearance.activeFindMatch.nsColor) : nil }
        showActiveLine()
        session.takeScroll().map(scroll)
        stage = nil
        viewportDidChange()
        waiting.take().map(sync)
    }

    private func connect(_ requested: EditorHost, isKept: Bool) {
        let (behavior, locale) = (requested.behavior, requested.locale)
        scrollView.motionScale = requested.theme.motion
        scrollView.height = behavior.height
        textView.documentUndoManager = requested.document.undoManager
        textView.focusRingType = requested.focusModality != .pointer ? .exterior : .none
        textView.usesFindBar = behavior.find == nil
        textView.isIncrementalSearchingEnabled = behavior.find == nil
        textView.prompt = requested.prompt?.resolved(in: locale)
        textView.completionTriggers = behavior.completions?.triggers ?? []
        textView.readers = requested.mode.readers + (behavior.files.map(EditorTextView.PasteboardReader.files) ?? [])
        textView.writers = requested.mode.writers
        textView.setAccessibilityPlaceholderValue(textView.prompt)
        textView.setAccessibilityLabel(requested.title.resolved(in: locale))
        textView.assist(behavior.assistance?.wrappedValue ?? requested.configuration.assistance, keepsChoice: isKept)
        gutterView.host = requested
    }

    private func restyle(_ look: EditorHost.Look) {
        let (palette, configuration, style) = (look.appearance.resolved, look.configuration, rendering.style)
        textView.isEditable = configuration.isEditable
        textView.textContainerInset = look.metrics.textContainerInset
        textView.backgroundColor = palette[.codeCanvas].nsColor
        textView.insertionPointColor = palette[.insertionPoint].nsColor
        textView.promptColor = palette[.comment].nsColor
        textView.selectedTextAttributes = [.backgroundColor: look.appearance.selection.nsColor]
        textView.baseWritingDirection = style.paragraph.baseWritingDirection
        textView.defaultParagraphStyle = style.paragraph
        textView.typingAttributes = style.attributes
        textView.isHorizontallyResizable = !configuration.wrapsLines
        textView.autoresizingMask = configuration.wrapsLines ? [.width] : []
        scrollView.isRightToLeft = look.isRightToLeft
        scrollView.hasHorizontalScroller = !configuration.wrapsLines
        scrollView.leadingGutterView = configuration.showsLineNumbers ? gutterView : nil
        scrollView.resizeDocument()
    }

    func detach() {
        waiting = nil
        textView.controller = nil
        textView.endInput()
        commit(isTyping: false)
        mounted.map(saveScroll)
        editor?.document.endTyping()
        editor?.session.hasActiveInput = false
        (mounted, stage) = (nil, .closed)
        rendering.detach()
        textView.delegate = nil
        textView.documentUndoManager = nil
        (textView.readers, textView.writers) = ([], [:])
        gutterView.host = nil
        textView.removeAllToolTips()
    }

    // --- [VIEWPORT]

    private func saveScroll(of mounted: Mounted) {
        mounted.host.session.scrollPosition = mounted.version.isSameLineage(as: mounted.host.document.version) ? scrollView.scrollPosition : nil
    }

    func viewportDidChange() {
        gutterView.measureMarks()
        scrollView.refreshGutterWidth()
        scrollView.overscroll(by: editor?.behavior.overscroll ?? 0)
        scrollView.settle(find: rendering.find?.active, isReady: stage == nil && !textView.holdsInput)
        gutterView.needsDisplay = true
        textView.removeAllToolTips()
        unsafe textView.addToolTip(textView.visibleRect, owner: self, userData: nil)
    }

    func refreshInk(in range: NSTextRange) { rendering.refresh(range) }

    func view(_: NSView, stringForToolTip _: NSView.ToolTipTag, point: NSPoint, userData _: UnsafeMutableRawPointer?) -> String {
        problems(at: textView.characterIndexForInsertion(at: point)).joined(separator: "\n")
    }

    private func problems(at offset: Int) -> [String] { rendering.contents.problems.overlapping(offset..<offset).map(\.message) }

    private func scroll(_ request: EditorSession.ScrollRequest) {
        scrollView.destination.request = request
        let messages = request.target == .selection ? problems(at: textView.selectedRange().location) : []
        (messages.isEmpty ? nil : messages.joined(separator: "\n")).map { message in AccessibilityNotification.Announcement(message).post() }
    }

    func focusDidChange() {
        editor?.document.endTyping()
        showActiveLine()
    }

    private func showActiveLine() {
        let line = configuration.highlightsCurrentLine ? rendering.contents.lines.lineIndex(atUTF16Offset: textView.selectedRange().location) : nil
        let isShown = line != nil && textView.isFocused && editor?.appearsActive == true
        textView.currentLineColor = isShown ? rendering.look?.appearance.resolved[.currentLine].nsColor : nil
        gutterView.activeLine = line
        gutterView.highlightsActiveLine = isShown
    }

    // --- [ACCESSIBILITY]

    var offeredRotors: [NSAccessibilityCustomRotor] { rotors.offered(in: editor?.locale ?? .current) }

    func landmarks(_ kind: EditorLandmark.Kind) -> AnyCollection<EditorLandmark> {
        let (contents, locale) = (rendering.contents, editor?.locale ?? .current)
        let (lines, numbers) = (contents.lines, 1...contents.lines.lineCount)
        func landmark(_ line: Int, _ label: LocalizedStringResource? = nil) -> EditorLandmark { EditorLandmark(range: lines.lineRange(forLine: line), label: label?.resolved(in: locale)) }
        return switch kind {
        case .matches: AnyCollection((rendering.find?.matches ?? []).map { range in EditorLandmark(range: range) })
        case .problems: AnyCollection(contents.problems.ordered.map { problem in EditorLandmark(range: problem.range, label: problem.message) })
        case .breakpoints: AnyCollection(gutterView.breakpoints.filter(numbers.contains).sorted().map { line in landmark(line - 1) })
        case .changes:
            AnyCollection(
                gutterView.diffMarkers.filter { line, _ in numbers.contains(line) }.sorted { left, right in left.key < right.key }.map { line, marker in landmark(line - 1, marker.label) })
        case .marks: AnyCollection(numbers.lazy.flatMap { [gutterView] line in gutterView.marks(on: line - 1).compactMap(\.label).map { label in landmark(line - 1, label) } })
        case .folds: AnyCollection(contents.folds.map(\.lowerBound).sorted().map { start in landmark(lines.lineIndex(atUTF16Offset: start) - 1) })
        case .headings:
            AnyCollection(
                rendering.highlighting.markdownRuns.filter { run in run.level != nil }.map { run in lines.lineIndex(atUTF16Offset: run.range.location) }.uniqued().map { line in landmark(line) })
        }
    }

    var offeredActions: [NSAccessibilityCustomAction] {
        let (contents, locale) = (rendering.contents, editor?.locale ?? .current)
        let hasProblems = !contents.problems.ordered.isEmpty
        let offered: [(title: LocalizedStringResource, command: CodeEditingCommand, isOffered: Bool)] = [
            (.toggleFold, .toggleFold, true), (.unfoldAll, .unfoldAll, !contents.folds.isEmpty), (.nextProblem, .nextProblem, hasProblems), (.previousProblem, .previousProblem, hasProblems)
        ]
        let commands = offered.filter(\.isOffered).map { title, command, _ in
            NSAccessibilityCustomAction(name: title.resolved(in: locale)) { [weak self] in self?.perform(command) ?? false }
        }
        let marks = gutterView.actions(on: contents.lines.lineIndex(atUTF16Offset: textView.selectedRange().location)).map { title, act in
            NSAccessibilityCustomAction(name: title.resolved(in: locale)) {
                act()
                return true
            }
        }
        return commands + marks
    }

    // --- [FINDING]

    func finding(_ action: NSTextFinder.Action) -> (@MainActor () -> Void)? {
        let find = editor?.behavior.find
        return switch (action, find?.query) {
        case (.showFindInterface, _), (.showReplaceInterface, _): find?.show
        case (.nextMatch, let query?) where editor?.found?.matches.isEmpty == false: { query.wrappedValue.step(by: 1) }
        case (.previousMatch, let query?) where editor?.found?.matches.isEmpty == false: { query.wrappedValue.step(by: -1) }
        case (.setSearchString, let query?) where textView.selectedRange().length > 0:
            { [textView] in
                query.wrappedValue.pattern = (textView.string as NSString).substring(with: textView.selectedRange())
                query.wrappedValue.sharePattern()
            }
        case (_, _): nil
        }
    }

    // --- [ASSISTANCE]

    func accept(_ chosen: TextAssistance) -> TextAssistance? {
        editor?.behavior.assistance.map { assistance in
            assistance.wrappedValue = chosen
            return assistance.wrappedValue
        }
    }

    private func verbatimRanges(in range: NSRange) -> [NSRange] {
        rendering.highlighting.markdownRuns.overlapping(range, at: \.range).filter { run in run.intent.contains(.code) || run.target != nil }.map { run in NSIntersectionRange(run.range, range) }
    }

    private func isVerbatim(_ range: NSRange) -> Bool { !verbatimRanges(in: NSRange(location: range.location, length: max(1, range.length))).isEmpty }

    func textView(_: NSTextView, shouldSetSpellingState value: Int, range: NSRange) -> Int { isVerbatim(range) ? 0 : value }

    func textView(_: NSTextView, writingToolsIgnoredRangesInEnclosingRange enclosing: NSRange) -> [NSValue] { verbatimRanges(in: enclosing).map { range in NSValue(range: range) } }

    func textViewWritingToolsWillBegin(_: NSTextView) { setRewriting(true) }

    func textViewWritingToolsDidEnd(_: NSTextView) { setRewriting(false) }

    private func setRewriting(_ isRewriting: Bool) {
        textView.isRewriting = isRewriting
        inputDidChange()
    }

    func textView(_ view: NSTextView, completions words: [String], forPartialWordRange range: NSRange, indexOfSelectedItem _: UnsafeMutablePointer<Int>?) -> [String] {
        editor?.behavior.completions?.words(source.substring(with: range), view.string, range.location) ?? words
    }

    // --- [EDITING]

    func textView(_: NSTextView, shouldChangeTextInRanges ranges: [NSValue], replacementStrings: [String]?) -> Bool {
        native.propose(ranges.map(\.rangeValue), replacementStrings, in: source)
        return true
    }

    func textStorage(_ storage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        textView.isBlank = storage.length == 0
        switch (stage, mounted) {
        case (nil, .some) where editedMask.contains(.editedCharacters): follow(native.record(range, changeInLength: delta, in: storage.mutableString), in: storage.mutableString)
        case (_, _): ()
        }
    }

    private func follow(_ edit: EditorSourceEdit, in text: NSString) {
        rendering.follow(edit, in: text)
        scrollView.destination = EditorViewport.Destination()
    }

    func textDidChange(_: Notification) { publish(isTyping: false) }

    func inputDidChange() { publish(isTyping: textView.actionName == nil) }

    private func publish(isTyping: Bool) {
        editor?.session.hasActiveInput = textView.holdsInput
        commit(isTyping: isTyping).map { host in mount(waiting.take() ?? host) }
    }

    @discardableResult private func commit(isTyping: Bool) -> EditorHost? {
        (phase == .ready || phase == .pendingEdit ? mounted : nil).map { current in
            let (document, contents) = (current.host.document, rendering.contents)
            let edit = (isCurrent ? native.recorded : nil)?.effective(in: document.text) ?? EditorSourceEdit([])
            let change = edit.isEmpty ? document.change(edit) : EditorChange(edit: edit, text: textView.string, lines: contents.lines)
            let position = EditorSession.Position(folds: contents.folds).selecting(textView.selections, in: change.text)
            (stage, native) = (.updating, NativeEdit())
            document.commit(
                change, at: current.version, selecting: position, in: current.host.session, actionName: textView.actionName.map { name in String(localized: name) }, isTyping: isTyping)
            mounted?.version = edit.isEmpty ? current.version : document.version
            stage = nil
            return current.host
        }
    }

    func textViewDidChangeSelection(_: Notification) {
        switch (phase, editor) {
        case (.ready, let editor?) where isCurrent:
            editor.session.move(to: editor.session.position.selecting(textView.selections, in: editor.document.text))
            showActiveLine()
        case (_, _): ()
        }
        textView.assistsInPlace = !isVerbatim(textView.selectedRange())
        rendering.reveal(textView.selections.flatMap(\.ranges))
    }

    // --- [INPUT]

    func textView(_: NSTextView, doCommandBy command: Selector) -> Bool { performLineCommand(for: command) || textView.performAtEachSelection(command) || performEntry(for: command) }

    private func performLineCommand(for selector: Selector) -> Bool {
        let isSpanning = textView.selections.flatMap(\.ranges).contains { range in range.length > 0 }
        let command: CodeEditingCommand? =
            switch selector {
            case #selector(NSResponder.insertTab(_:)) where isSpanning || opening != nil: .indentLines
            case #selector(NSResponder.insertBacktab(_:)): .outdentLines
            default: nil
            }
        return command.map(perform) == true
    }

    private func performEntry(for selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): continueLine()
        case #selector(NSResponder.insertTab(_:)): enter(configuration.indentation.unit(in: editor?.document.text ?? ""))
        default: false
        }
    }

    private func enter(_ text: String, replacing range: NSRange? = nil) -> Bool {
        let place = textView.hasMarkedText() || textView.selectedRanges.count > 1 ? nil : range ?? textView.selectedRange()
        place.map { place in textView.insertText(text, replacementRange: place) }
        return place != nil
    }

    private var opening: (line: NSRange, text: MarkdownLineOpening)? {
        let caret = textView.selectedRange().location
        let line = source.lineRange(for: NSRange(location: caret, length: 0))
        let isCode = rendering.highlighting.markdownRuns.overlapping(NSRange(location: line.location, length: 1), at: \.range).contains { run in run.intent == .code }
        let opening = rendering.look?.mode.usesSourceTypography == false && !isCode ? MarkdownLineOpening(source.substring(with: line)[...]) : nil
        return opening.flatMap { opening in caret >= line.location + opening.length ? (line, opening) : nil }
    }

    private func continueLine() -> Bool {
        let (caret, lines) = (textView.selectedRange().location, rendering.contents.lines)
        let line = NSRange(lines.lineStart(forLine: lines.lineIndex(atUTF16Offset: caret))..<caret)
        return switch opening {
        case (let line, let opening)? where opening.isEmpty: enter("", replacing: NSRange(location: line.location, length: opening.length))
        case (_, let opening)?: enter("\n" + opening.next)
        case nil: enter(configuration.indentation.newline(after: source.substring(with: line), in: editor?.document.text ?? ""))
        }
    }

    func receive(_ key: String?) -> Bool { key?.first.flatMap { key in editor?.behavior.onCommandKey?(key) } ?? false }

    func perform(_ command: CodeEditingCommand) -> Bool {
        let host = phase == .ready && isCurrent && (configuration.isEditable || !command.editsText) ? editor : nil
        host?.session.perform(command, indentation: configuration.indentation, tabWidth: configuration.tabWidth)
        host.map(mount)
        return host != nil
    }

    var placement: EditorTextView.Placement? {
        let range = textView.rangeForUserTextChange
        return range.location == NSNotFound ? nil : editor.map { editor in .init(session: editor.session, version: editor.document.version, range: range) }
    }

    func link(at offset: Int) -> (@MainActor () -> Void)? {
        editor.flatMap { editor in
            rendering.highlighting.target(at: offset, in: editor.document.version, of: editor.mode.provider).map { target -> @MainActor () -> Void in { editor.open(target) } }
        }
    }

    func textView(_: NSTextView, clickedOnLink _: Any, at index: Int) -> Bool {
        link(at: index)?()
        return rendering.look?.mode.usesSourceTypography == false
    }
}

struct EditorHost: NSViewRepresentable {
    struct Appearance: Equatable {
        let resolved: ResolvedPalette
        let traits: [SyntaxRole: InlinePresentationIntent]
        let selection: PerceptualColor
        let findMatch: PerceptualColor
        let activeFindMatch: PerceptualColor
    }

    struct Style {
        var font = Font.body
        var numbers = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        var paragraph = NSParagraphStyle.default
        var attributes: [NSAttributedString.Key: Any] = [:]
    }

    struct Look: Equatable {
        let appearance: Appearance
        let mode: Mode
        let configuration: CodeEditorConfiguration
        let layoutDirection: LayoutDirection
        let metrics: EditorMetrics
        let typography: Typography
        let fontContext: Font.Context

        var isRightToLeft: Bool { (configuration.writingDirection ?? layoutDirection) == .rightToLeft }

        var style: Style {
            let code = configuration.fontSize.map { size in Font.system(size: size, design: .monospaced) } ?? typography.code
            let font = mode.usesSourceTypography ? code : typography.body
            let native = font.resolve(in: fontContext).ctFont as NSFont
            let paragraph = NSMutableParagraphStyle()
            paragraph.baseWritingDirection = isRightToLeft ? .rightToLeft : configuration.writingDirection == .leftToRight ? .leftToRight : .natural
            paragraph.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: native]).width * CGFloat(configuration.tabWidth)
            paragraph.tabStops = []
            let numbers = NSFont.monospacedDigitSystemFont(ofSize: max(10, (code.resolve(in: fontContext).ctFont as NSFont).pointSize - 1), weight: .regular)
            return Style(font: font, numbers: numbers, paragraph: paragraph, attributes: [.font: native, .foregroundColor: appearance.resolved[.plain].nsColor, .paragraphStyle: paragraph])
        }
    }

    enum Mode: Equatable, Sendable {
        case code(CodeHighlighter?)
        case markdown(MarkdownEditingConfiguration)

        private var traits: (usesSourceTypography: Bool, provider: CodeHighlighter.ID?, marks: MarkdownMarks) {
            switch self {
            case .code(let provider): (true, provider?.id, .shown)
            case .markdown(let configuration): (false, configuration.id, configuration.marks)
            }
        }

        var usesSourceTypography: Bool { traits.usesSourceTypography }
        var provider: CodeHighlighter.ID? { traits.provider }
        var marks: MarkdownMarks { traits.marks }

        @MainActor var readers: [EditorTextView.PasteboardReader] {
            usesSourceTypography ? [] : [.init(type: .html, otherwise: .string) { board, insert in board.string(forType: .html).flatMap(HTMLNode.markdown).map(insert) }]
        }

        @MainActor var writers: [NSPasteboard.PasteboardType: @MainActor (String) -> String?] { usesSourceTypography ? [:] : [.html: { text in MarkdownNode.html(of: text) }] }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.traits == rhs.traits }
    }

    let title: LocalizedStringResource
    let session: EditorSession
    let presentation: EditorSession.Presentation
    let mode: Mode
    let configuration: CodeEditorConfiguration
    var prompt: LocalizedStringResource?

    @Environment(\.theme) var theme
    @Environment(\.editorAppearance) var appearance
    @Environment(\.editorMetrics) private var editorMetrics
    @Environment(\.editorBehavior) var behavior
    @Environment(\.locale) var locale
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.resolvedFocusModality) var focusModality
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.appearsActive) var appearsActive
    @Environment(\.isEnabled) var isEnabled
    @Environment(\.openURL) private var openURL

    var document: EditorDocument { session.document }
    var found: FindQuery.Presentation? { behavior.find?.query.wrappedValue.presentation(in: document.text, selections: session.selectedRanges) }
    var isSuspended: Bool { renderActivity == .paused || windowObserver.map { observer in observer.windowNumber != 0 && observer.isOccluded } ?? false }

    var look: Look {
        var active = configuration
        active.isEditable = configuration.isEditable && isEnabled
        return Look(
            appearance: appearance, mode: mode, configuration: active, layoutDirection: layoutDirection, metrics: editorMetrics, typography: theme.typography, fontContext: fontContext)
    }

    func open(_ link: MarkdownEditingConfiguration.Link) {
        switch mode {
        case .markdown(let configuration) where configuration.open != nil: _ = configuration.open?(link)
        case .markdown, .code: openURL(link.url)
        }
    }

    func makeCoordinator() -> EditorTextController { EditorTextController() }

    func makeNSView(context: Context) -> EditorViewport { context.coordinator.scrollView }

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

struct EditorView: View {
    let title: LocalizedStringResource
    let session: EditorSession
    let mode: EditorHost.Mode
    let configuration: CodeEditorConfiguration
    let prompt: LocalizedStringResource?

    @Environment(\.theme) private var theme
    @Environment(\.editorBehavior.header) private var header
    @Environment(\.editorBehavior.onSelectionChange) private var onSelectionChange

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch header {
            case .visible, .automatic:
                HStack {
                    Text(title).textRole(.headline)
                    Spacer(minLength: 0)
                    CopyButton(Text(.copyCode), text: session.document.text).labelStyle(.iconOnly).imageScale(.small).buttonStyle(.surface(in: .circle)).actionPresentation(.icon)
                }
            case .hidden: EmptyView()
            }
            EditorHost(title: title, session: session, presentation: session.presentation, mode: mode, configuration: configuration, prompt: prompt)
        }.onChange(of: session.selectedRanges) { _, ranges in
            onSelectionChange?(ranges, ranges.map { range in session.document.lineIndex.position(atUTF16Offset: range.location) })
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    fileprivate var editorAppearance: EditorHost.Appearance {
        let palette = resolvedPalette
        let (selection, found, active) = (palette.drawn(.selection, in: self).color, palette.drawn(.findMatch, in: self).color, palette.drawn(.activeFindMatch, in: self).color)
        return EditorHost.Appearance(resolved: palette, traits: theme.codeTraits, selection: selection, findMatch: found, activeFindMatch: active)
    }
}

extension CodeDiffMarker {
    fileprivate var label: LocalizedStringResource {
        switch self {
        case .addition: .added
        case .removal: .removed
        case .modification: .changed
        }
    }
}

extension EditorTextView.PasteboardReader {
    fileprivate static func files(_ text: @escaping @MainActor ([URL]) -> String?) -> [Self] {
        let images = [(NSPasteboard.PasteboardType.png, "png"), (.tiff, "tiff")].map { type, suffix in
            Self(type: type, isLast: true) { board, insert in board.data(forType: type)?.offer(as: suffix) { file in text([file]).map(insert) == true } }
        }
        return [
            Self(type: .fileURL, otherwise: .string) { board, insert in
                text(board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).map(insert)
            }
        ] + images
    }
}

extension Data {
    fileprivate func offer(as suffix: String, to accept: (URL) -> Bool) -> Bool {
        do throws(InterfaceError) {
            let home = URL.homeDirectory
            let folder = try InterfaceError.filing(home) { try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: home, create: true) }
            let file = folder.appending(path: "Image.\(suffix)")
            let offered = Result { () throws(InterfaceError) in
                try InterfaceError.filing(file) { try write(to: file) }
                return accept(file)
            }
            switch offered {
            case .success(true): return true
            case .success, .failure:
                return try InterfaceError.withCleanup(offered.get) { () throws(InterfaceError) in try InterfaceError.filing(folder) { try FileManager.default.removeItem(at: folder) } }
            }
        } catch {
            editorLogger.error("A pasted image could not be stored", metadata: ["error": "\(error)"])
            return false
        }
    }
}
