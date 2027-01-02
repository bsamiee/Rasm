internal import Algorithms
internal import AppKit
internal import CasePaths
internal import Color
internal import ColorUI
private import Encoding
internal import Foundation
private import Logging
internal import SwiftUI

// --- [VALUES] --------------------------------------------------------------------------

private let editorLogger = Logger(label: String(reflecting: EditorTextController.self))

// --- [TYPES] ---------------------------------------------------------------------------

struct EditorHost: NSViewRepresentable {
    func saveScroll(from scrollView: EditorViewport) { session.scrollPosition = presentation.version.isSameLineage(as: document.version) ? scrollView.scrollPosition : nil }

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
            let base = mode.markdown == nil ? typography.code : typography.body
            let font = configuration.fontSize.map { size in base.scaled(by: size / base.resolve(in: fontContext).pointSize) } ?? base
            let native = font.resolve(in: fontContext).ctFont as NSFont
            let paragraph = NSMutableParagraphStyle()
            paragraph.baseWritingDirection =
                switch configuration.writingDirection {
                case .rightToLeft?: .rightToLeft
                case .leftToRight?: .leftToRight
                case nil: layoutDirection == .rightToLeft ? .rightToLeft : .natural
                @unknown default: .natural
                }
            paragraph.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: native]).width * CGFloat(configuration.tabWidth)
            paragraph.tabStops = []
            let numbers = typography.caption.monospacedDigit().resolve(in: fontContext).ctFont as NSFont
            return Style(font: font, numbers: numbers, paragraph: paragraph, attributes: [.font: native, .foregroundColor: appearance.resolved[.plain].nsColor, .paragraphStyle: paragraph])
        }

        @MainActor func apply(to scrollView: EditorViewport, gutterView: CodeLineGutterView, style: Style) {
            let textView = scrollView.textView
            let palette = appearance.resolved
            textView.isEditable = configuration.isEditable
            textView.textContainerInset = metrics.textContainerInset
            textView.backgroundColor = palette[.codeCanvas].nsColor
            textView.insertionPointColor = palette[.insertionPoint].nsColor
            textView.promptColor = palette[.comment].nsColor
            textView.selectedTextAttributes = [.backgroundColor: appearance.selection.nsColor]
            textView.baseWritingDirection = style.paragraph.baseWritingDirection
            textView.defaultParagraphStyle = style.paragraph
            textView.typingAttributes = style.attributes
            textView.isHorizontallyResizable = !configuration.wrapsLines
            textView.autoresizingMask = configuration.wrapsLines ? [.width] : []
            scrollView.isRightToLeft = isRightToLeft
            scrollView.hasHorizontalScroller = !configuration.wrapsLines
            scrollView.leadingGutterView = configuration.showsLineNumbers ? gutterView : nil
            scrollView.resizeDocument()
        }
    }

    @CasePathable @dynamicMemberLookup enum Mode: Equatable, Sendable {
        case code(CodeHighlighter?)
        case markdown(MarkdownEditingConfiguration)

        var provider: CodeHighlighter.ID? {
            switch self {
            case .code(let provider): provider?.id
            case .markdown(let configuration): configuration.id
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.provider == rhs.provider }
    }

    let title: LocalizedStringResource
    let session: EditorSession
    var presentation: EditorSession.Presentation
    let mode: Mode
    let configuration: CodeEditorConfiguration
    var prompt: LocalizedStringResource?

    @Environment(\.theme) var theme
    @Environment(\.motionPolicy) var motionPolicy
    @Environment(\.hairlineWidth) var hairline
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
        return Look(appearance: appearance, mode: mode, configuration: active, layoutDirection: layoutDirection, metrics: editorMetrics, typography: theme.typography, fontContext: fontContext)
    }

    func open(_ link: MarkdownEditingConfiguration.Link) {
        switch mode.markdown?.open {
        case let open?: _ = open(link)
        case nil: openURL(link.url)
        }
    }

    func makeCoordinator() -> EditorTextController { EditorTextController() }
    func makeNSView(context: Context) -> EditorViewport { context.coordinator.scrollView }
    func updateNSView(_: EditorViewport, context: Context) { context.coordinator.sync(self) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: EditorViewport, context _: Context) -> CGSize? {
        switch behavior.height {
        case .fills: return nil
        case .fits(let limits):
            let width = proposal.width?.positiveFinite ?? nsView.bounds.width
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

    @Environment(\.theme.spacing.xs) private var spacing
    @Environment(\.editorBehavior.header) private var header
    @Environment(\.editorBehavior.onSelectionChange) private var onSelectionChange

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            header != .hidden
                ? HStack {
                    Text(title).textRole(.headline)
                    Spacer(minLength: 0)
                    CopyButton(Text(.copyCode), text: session.document.text).labelStyle(.iconOnly).imageScale(.small).buttonStyle(.surface(in: .circle)).actionPresentation(.icon)
                } : nil
            EditorHost(title: title, session: session, presentation: session.presentation, mode: mode, configuration: configuration, prompt: prompt)
        }.onChange(of: session.selectedRanges) { _, ranges in onSelectionChange?(ranges, ranges.map { range in session.document.lineIndex.position(atUTF16Offset: range.location) }) }
    }
}

@MainActor final class EditorTextController: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate, NSViewToolTipOwner, NSAccessibilityCustomRotorItemSearchDelegate {
    private struct NativeEdit {
        private var proposal: (edit: EditorSourceEdit, result: String)?
        private(set) var recorded: EditorSourceEdit?

        mutating func propose(_ ranges: [NSRange], _ texts: [String]?, in text: NSString) {
            proposal = texts.flatMap { texts in EditorSourceEdit.proposed(ranges, texts, in: text.length) }.map { edit in (edit, edit.replacement(in: text)) }
        }

        mutating func record(_ range: NSRange, changeInLength delta: Int, in text: NSString) -> EditorSourceEdit {
            let stated = proposal.flatMap { edit, result in
                let inserted = NSRange(location: edit.span.location, length: result.utf16.count)
                return edit.lengthChange == delta && inserted == range && text.substring(with: inserted).hasSameBytes(as: result) ? edit : nil
            }
            let edit = stated ?? EditorSourceEdit([.init(range: NSRange(location: range.location, length: range.length - delta), text: text.substring(with: range))])
            (proposal, recorded) = (nil, recorded?.followed(by: edit) ?? edit)
            return edit
        }
    }

    private enum Phase { case unmounted, ready, nativeInput, pendingEdit, updating, closed }

    let scrollView: EditorViewport
    private let rendering: EditorRendering
    private let gutterView: CodeLineGutterView
    private lazy var rotors = Dictionary(
        uniqueKeysWithValues: EditorBehavior.Rotor.allCases.map { kind in (kind, NSAccessibilityCustomRotor(rotorType: kind.traits.isHeading ? .heading : .custom, itemSearchDelegate: self)) })
    private var editor: EditorHost?
    private var waiting: EditorHost?
    private var stage: Phase?
    private var native = NativeEdit()
    private var removeFallbackObserver: (@MainActor () -> Void)?

    override init() {
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        rendering = EditorRendering(container: container)
        scrollView = EditorViewport(textContainer: container)
        gutterView = CodeLineGutterView(rendering)
        super.init()
        let fallback = NotificationCenter.default.addObserver(forName: NSTextView.willSwitchToNSLayoutManagerNotification, object: textView, queue: nil) { _ in
            editorLogger.error("NSTextView switched to TextKit 1")
        }
        removeFallbackObserver = { NotificationCenter.default.removeObserver(fallback) }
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
    }

    var textView: EditorTextView { scrollView.textView }
    private var configuration: CodeEditorConfiguration { rendering.look?.configuration ?? CodeEditorConfiguration() }
    private var source: NSString { rendering.storage?.mutableString ?? "" }
    private var isCurrent: Bool { editor.map { $0.presentation.version == $0.document.version } ?? false }

    private var phase: Phase {
        let input: Phase = textView.holdsInput ? .nativeInput : native.recorded == nil ? .ready : .pendingEdit
        return stage ?? (editor == nil ? .unmounted : input)
    }

    // --- [SYNCHRONIZATION]

    func sync(_ requested: EditorHost?) {
        let (nextWaiting, work): (EditorHost?, (@MainActor () -> Void)?) =
            switch (phase, requested) {
            case (.unmounted, let host?), (.ready, let host?): (waiting, { self.mount(host) })
            case (.nativeInput, let host?) where editor?.session !== host.session: (host, self.textView.endInput)
            case (_, nil), (.closed, _): (waiting, nil)
            case (.nativeInput, _), (.pendingEdit, _), (.updating, _): (requested, nil)
            }
        waiting = nextWaiting
        work?()
    }

    func detach() {
        let finish: (@MainActor () -> Void)? = stage == nil ? editor.map { current in { self.commit(current, isTyping: false) } } : nil
        (stage, waiting) = (.closed, nil)
        removeFallbackObserver.take()?()
        scrollView.detach()
        finish?()
        editor?.saveScroll(from: scrollView)
        scrollView.leadingGutterView = nil
        editor?.document.endTyping()
        editor?.session.hasActiveInput = false
        (editor, gutterView.host) = (nil, nil)
        rendering.detach()
    }

    private func mount(_ host: EditorHost) {
        let (session, document, previous) = (host.session, host.document, editor)
        let isKept = previous?.session === session
        let departed = isKept ? nil : previous
        departed?.document.endTyping()
        departed?.saveScroll(from: scrollView)
        let startPlace: EditorSession.ScrollPosition? =
            switch previous {
            case let previous? where isKept && previous.presentation.version.isSameLineage(as: document.version): nil
            case .some where isKept: .top
            case .some, nil: session.scrollPosition ?? .top
            }
        scrollView.begin(at: startPlace)
        (waiting, stage, native) = (nil, .updating, NativeEdit())
        var requested = host
        requested.presentation = session.presentation
        editor = requested
        connect(requested, isKept: isKept)
        rendering.display(requested, from: previous?.presentation.version)?.apply(to: scrollView, gutterView: gutterView, style: rendering.style)
        textView.install(session.position.selections)
        rendering.reveal(session.selectedRanges)
        textView.findMark = rendering.find?.active.flatMap { range in range.length == 0 ? .init(range: range, color: requested.appearance.activeFindMatch.nsColor) : nil }
        showActiveLine()
        let request = session.takeScroll()
        scrollView.destination = request.map { request in .init(place: request.target == .selection ? scrollView.destination.place : nil, request: request) } ?? scrollView.destination
        let messages = request?.target == .selection ? problems(at: textView.selectedRange().location) : []
        let announcement = messages.isEmpty ? nil : AccessibilityNotification.Announcement(messages.joined(separator: "\n"))
        announcement?.post()
        switch stage {
        case .closed: return
        default:
            stage = nil
            viewportDidChange()
            sync(waiting.take())
        }
    }

    private func connect(_ requested: EditorHost, isKept: Bool) {
        let (behavior, locale) = (requested.behavior, requested.locale)
        scrollView.motion = (requested.theme.motion, requested.motionPolicy)
        scrollView.height = behavior.height
        textView.documentUndoManager = requested.document.undoManager
        textView.focusRingType = requested.focusModality != .pointer ? .exterior : .none
        textView.usesFindBar = behavior.find == nil
        textView.isIncrementalSearchingEnabled = behavior.find == nil
        textView.prompt = requested.prompt?.resolved(in: locale)
        textView.completionTriggers = behavior.completions?.triggers ?? []
        let isMarkdown = requested.mode.markdown != nil
        let html = EditorTextView.PasteboardReader(type: .html, otherwise: .string) { board, insert in board.string(forType: .html).flatMap(HTMLNode.markdown).map(insert) }
        textView.readers = (isMarkdown ? [html] : []) + (behavior.files.map(EditorTextView.PasteboardReader.files) ?? [])
        textView.writers = isMarkdown ? [.html: { text in MarkdownNode.html(of: text) }] : [:]
        textView.setAccessibilityPlaceholderValue(textView.prompt)
        textView.setAccessibilityLabel(requested.title.resolved(in: locale))
        textView.assist(behavior.assistance?.wrappedValue ?? requested.configuration.assistance, keepsChoice: isKept)
        gutterView.host = requested
    }

    // --- [VIEWPORT]

    func viewportDidChange() {
        gutterView.measureMarks()
        scrollView.refreshGutterWidth()
        scrollView.overscroll(by: editor?.behavior.overscroll ?? 0)
        scrollView.settle(find: rendering.find?.active, isReady: stage == nil && !textView.holdsInput)
        gutterView.needsDisplay = true
    }

    func refreshInk(in range: NSTextRange) { rendering.refresh(range) }

    func view(_: NSView, stringForToolTip _: NSView.ToolTipTag, point: NSPoint, userData _: UnsafeMutableRawPointer?) -> String {
        problems(at: textView.characterIndexForInsertion(at: point)).joined(separator: "\n")
    }

    func focusDidChange() {
        editor?.document.endTyping()
        showActiveLine()
    }

    private func problems(at offset: Int) -> [String] { rendering.contents.problems.overlapping(offset..<offset).map(\.message) }

    private func showActiveLine() {
        let line = configuration.highlightsCurrentLine ? rendering.contents.lines.lineIndex(atUTF16Offset: textView.selectedRange().location) : nil
        let isShown = line != nil && textView.isFocused && editor?.appearsActive == true
        textView.currentLineColor = isShown ? rendering.look?.appearance.resolved[.currentLine].nsColor : nil
        gutterView.activeLine = line
        gutterView.highlightsActiveLine = isShown
    }

    // --- [ACCESSIBILITY]

    var offeredRotors: [NSAccessibilityCustomRotor] {
        (editor?.behavior.rotors ?? []).uniqued().compactMap { kind in
            let rotor = landmarks(kind).isEmpty ? nil : rotors[kind]
            rotor?.label = kind.traits.label.resolved(in: editor?.locale ?? .current)
            return rotor
        }
    }

    func rotor(_ rotor: NSAccessibilityCustomRotor, resultFor parameters: NSAccessibilityCustomRotor.SearchParameters) -> NSAccessibilityCustomRotor.ItemResult? {
        let current = parameters.currentItem
        let kind = editor?.behavior.rotors.first { kind in rotors[kind] === rotor }
        let found = kind.map(landmarks)?.next(
            after: current?.targetRange.location, length: current?.targetRange.length, label: current?.customLabel, forward: parameters.searchDirection == .next, naming: parameters.filterString
        ) { landmark in landmark.label ?? textView.accessibilityString(for: landmark.range) ?? "" }
        return found.map { landmark in
            let result = NSAccessibilityCustomRotor.ItemResult(targetElement: textView)
            result.targetRange = landmark.range
            result.customLabel = landmark.label
            return result
        }
    }

    var offeredActions: [NSAccessibilityCustomAction] { acceptsCommands ? actions : [] }

    private var actions: [NSAccessibilityCustomAction] {
        let (contents, locale) = (rendering.contents, editor?.locale ?? .current)
        let hasProblems = !contents.problems.ordered.isEmpty
        let offered: [(title: LocalizedStringResource, command: CodeEditingCommand, isOffered: Bool)] = [
            (.toggleFold, .toggleFold, true), (.unfoldAll, .unfoldAll, !contents.folds.isEmpty), (.nextProblem, .nextProblem, hasProblems), (.previousProblem, .previousProblem, hasProblems)
        ]
        let commands = offered.filter(\.isOffered).map { title, command, _ in NSAccessibilityCustomAction(name: title.resolved(in: locale)) { [weak self] in self?.perform(command) ?? false } }
        let marks = gutterView.actions(on: contents.lines.lineIndex(atUTF16Offset: textView.selectedRange().location)).map { title, act in
            NSAccessibilityCustomAction(name: title.resolved(in: locale)) {
                act()
                return true
            }
        }
        return commands + marks
    }

    private func landmarks(_ kind: EditorBehavior.Rotor) -> AnyBidirectionalCollection<EditorLandmark> {
        let (contents, locale) = (rendering.contents, editor?.locale ?? .current)
        let (lines, numbers) = (contents.lines, 1...contents.lines.lineCount)
        func landmark(_ line: Int, _ label: LocalizedStringResource? = nil) -> EditorLandmark { EditorLandmark(range: lines.lineRange(forLine: line), label: label?.resolved(in: locale)) }
        return switch kind {
        case .matches: AnyBidirectionalCollection((rendering.find?.matches ?? []).lazy.map { range in EditorLandmark(range: range) })
        case .problems: AnyBidirectionalCollection(contents.problems.ordered.lazy.map { problem in EditorLandmark(range: problem.range, label: problem.message) })
        case .breakpoints: AnyBidirectionalCollection(gutterView.breakpoints.filter(numbers.contains).sorted().lazy.map { line in landmark(line - 1) })
        case .changes:
            AnyBidirectionalCollection(
                gutterView.diffMarkers.filter { line, _ in numbers.contains(line) }.sorted { left, right in left.key < right.key }.lazy.map { line, marker in landmark(line - 1, marker.mark.label) })
        case .marks:
            editor?.behavior.gutter.map { marks in AnyBidirectionalCollection(numbers.lazy.flatMap { line in marks(line).compactMap { mark in mark.label.map { label in landmark(line - 1, label) } } })
            } ?? AnyBidirectionalCollection([])
        case .folds: AnyBidirectionalCollection(contents.folds.map(\.lowerBound).sorted().lazy.map { start in landmark(lines.lineIndex(atUTF16Offset: start) - 1) })
        case .headings:
            AnyBidirectionalCollection(rendering.highlighting.markdownRuns.lazy.filter { run in run.level != nil }.map { run in landmark(lines.lineIndex(atUTF16Offset: run.range.location)) })
        }
    }

    // --- [ASSISTANCE]

    func accept(_ chosen: TextAssistance) -> TextAssistance? {
        editor?.behavior.assistance.map { assistance in
            assistance.wrappedValue = chosen
            return assistance.wrappedValue
        }
    }

    func textView(_: NSTextView, shouldSetSpellingState value: Int, range: NSRange) -> Int { isVerbatim(range) ? 0 : value }

    func textView(_: NSTextView, writingToolsIgnoredRangesInEnclosingRange enclosing: NSRange) -> [NSValue] { verbatimRanges(in: enclosing).map { range in NSValue(range: range) } }

    func textViewWritingToolsWillBegin(_: NSTextView) { setRewriting(true) }
    func textViewWritingToolsDidEnd(_: NSTextView) { setRewriting(false) }

    func textView(_ view: NSTextView, completions words: [String], forPartialWordRange range: NSRange, indexOfSelectedItem _: UnsafeMutablePointer<Int>?) -> [String] {
        editor?.behavior.completions?.words(source.substring(with: range), view.string, range.location) ?? words
    }

    private func verbatimRanges(in range: NSRange) -> [NSRange] {
        rendering.highlighting.markdownRuns.overlapping(range, at: \.range).filter { run in run.intent.contains(.code) || run.target != nil }.map { run in NSIntersectionRange(run.range, range) }
    }

    private func isVerbatim(_ range: NSRange) -> Bool { !verbatimRanges(in: NSRange(location: range.location, length: max(1, range.length))).isEmpty }

    private func setRewriting(_ isRewriting: Bool) {
        textView.isRewriting = isRewriting
        inputDidChange()
    }

    // --- [EDITING]

    func textView(_: NSTextView, shouldChangeTextInRanges ranges: [NSValue], replacementStrings: [String]?) -> Bool {
        native.propose(ranges.map(\.rangeValue), replacementStrings, in: source)
        return true
    }

    func textStorage(_ storage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        textView.isBlank = storage.length == 0
        switch editor {
        case .some where stage != .updating && editedMask.contains(.editedCharacters):
            let text = storage.mutableString
            rendering.follow(native.record(range, changeInLength: delta, in: text), in: text)
            scrollView.destination = EditorViewport.Destination()
        case .some, nil: return
        }
    }

    func textDidChange(_: Notification) { publish(isTyping: false) }
    func inputDidChange() { publish(isTyping: textView.actionName == nil) }

    func textViewDidChangeSelection(_: Notification) {
        defer { textView.assistsInPlace = !isVerbatim(textView.selectedRange()) }
        switch (phase, editor) {
        case (.ready, let host?) where isCurrent:
            host.session.move(to: host.session.position.selecting(textView.selections, in: host.document.text))
            rendering.reveal(host.session.selectedRanges)
            showActiveLine()
        default: return
        }
    }

    private func publish(isTyping: Bool) {
        editor?.session.hasActiveInput = textView.holdsInput
        switch (phase, editor) {
        case (.ready, let current?), (.pendingEdit, let current?):
            stage = .updating
            commit(current, isTyping: isTyping)
            switch stage {
            case .closed: return
            default: mount(waiting.take() ?? editor ?? current)
            }
        default: return
        }
    }

    private func commit(_ current: EditorHost, isTyping: Bool) {
        let (document, contents, version) = (current.document, rendering.contents, current.presentation.version)
        let edit = (isCurrent ? native.recorded : nil)?.effective(in: document.text) ?? EditorSourceEdit([])
        native = NativeEdit()
        let change = EditorChange(edit: edit, text: edit.isEmpty ? document.text : textView.string, lines: contents.lines)
        let position = EditorSession.Position(folds: contents.folds).selecting(textView.selections, in: change.text)
        document.commit(change, at: version, selecting: position, in: current.session, actionName: textView.actionName.map { name in name.resolved(in: current.locale) }, isTyping: isTyping)
        editor?.presentation = !edit.isEmpty && document.lastDelta?.from == version ? current.session.presentation : current.presentation
    }

    // --- [INPUT]

    var placement: EditorTextView.Placement? {
        let range = textView.rangeForUserTextChange
        return acceptsCommands && configuration.isEditable && range.clamped(in: source.length) == range
            ? editor.map { current in .init(session: current.session, version: current.presentation.version, range: range, selections: textView.selections) } : nil
    }

    private var acceptsCommands: Bool { phase == .ready && isCurrent && editor?.isEnabled == true && editor?.document.hasActiveInput == false }

    private var opening: (line: NSRange, text: MarkdownLineOpening)? {
        let caret = textView.selectedRange().location
        let line = source.lineRange(for: NSRange(location: caret, length: 0))
        let isCode = rendering.highlighting.markdownRuns.overlapping(NSRange(location: line.location, length: 1), at: \.range).contains { run in run.intent == .code }
        let opening = rendering.look?.mode.markdown != nil && !isCode ? MarkdownLineOpening(source.substring(with: line)[...]) : nil
        return opening.flatMap { opening in caret >= line.location + opening.length ? (line, opening) : nil }
    }

    func textView(_: NSTextView, doCommandBy command: Selector) -> Bool { performLineCommand(for: command) || textView.performAtEachSelection(command) || performEntry(for: command) }

    func receive(_ event: NSEvent) -> Bool {
        let behavior = acceptsCommands ? editor?.behavior : nil
        let keys = behavior == nil ? [] : event.keyboardShortcuts
        return switch keys.firstNonNil({ key in behavior?.shortcuts[key] }) {
        case let command?: perform(command)
        case nil where !event.isARepeat && configuration.isEditable: keys.contains { key in behavior?.onCommandKey?(key) == true }
        case nil: false
        }
    }

    func perform(_ command: CodeEditingCommand) -> Bool {
        switch editor {
        case let host? where acceptsCommands && (configuration.isEditable || !command.editsText):
            let handled = host.session.perform(command, indentation: configuration.indentation, tabWidth: configuration.tabWidth)
            mount(host)
            return handled
        case .some, nil: return false
        }
    }

    func finding(_ action: NSTextFinder.Action) -> (@MainActor () -> Void)? {
        (acceptsCommands ? editor?.behavior.find : nil).flatMap { find in
            let selection = self.textView.selectedRange()
            let hasMatches = self.editor?.found?.matches.isEmpty == false
            return switch action {
            case .showFindInterface: find.show
            case .showReplaceInterface where self.configuration.isEditable: find.show
            case .nextMatch where hasMatches, .previousMatch where hasMatches: { find.query.wrappedValue.step(by: action == .nextMatch ? 1 : -1) }
            case .setSearchString where selection.length > 0 && selection.clamped(in: self.source.length) == selection:
                { [source] in
                    find.query.wrappedValue.pattern = source.substring(with: selection)
                    find.query.wrappedValue.sharePattern()
                }
            default: nil
            }
        }
    }

    func link(at offset: Int) -> (@MainActor () -> Void)? {
        (acceptsCommands ? editor : nil).flatMap { editor in
            rendering.highlighting.target(at: offset, in: editor.document.version, of: editor.mode.provider).map { target -> @MainActor () -> Void in { editor.open(target) } }
        }
    }

    func textView(_: NSTextView, clickedOnLink _: Any, at index: Int) -> Bool {
        link(at: index)?()
        return rendering.look?.mode.markdown != nil
    }

    private func performLineCommand(for selector: Selector) -> Bool {
        let indents = selector == #selector(NSResponder.insertTab(_:)) && (textView.selections.contains { $0.ranges.contains { $0.length > 0 } } || opening != nil)
        let command: CodeEditingCommand? = indents ? .indentLines : selector == #selector(NSResponder.insertBacktab(_:)) ? .outdentLines : nil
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
        switch place {
        case let place?:
            textView.insertText(text, replacementRange: place)
            return true
        case nil: return false
        }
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    fileprivate var editorAppearance: EditorHost.Appearance {
        let palette = resolvedPalette
        let (selection, found, active) = (palette.drawn(.selection, in: self).color, palette.drawn(.findMatch, in: self).color, palette.drawn(.activeFindMatch, in: self).color)
        return EditorHost.Appearance(resolved: palette, traits: theme.codeTraits, selection: selection, findMatch: found, activeFindMatch: active)
    }
}

extension EditorTextView.PasteboardReader {
    fileprivate static func files(_ text: @escaping @MainActor ([URL]) -> String?) -> [Self] {
        let images = [(NSPasteboard.PasteboardType.png, "png"), (.tiff, "tiff")].map { type, suffix in
            Self(type: type, isLast: true) { board, insert in board.data(forType: type)?.offer(as: suffix) { file in text([file]).map(insert) == true } }
        }
        return [Self(type: .fileURL, otherwise: .string) { board, insert in text(board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).map(insert) }]
            + images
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
