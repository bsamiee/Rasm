import Algorithms
import AppKit
public import Foundation
import HeapModule
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct CodeSyntaxSpan: Equatable, Sendable {
    public let range: NSRange
    public let role: EditorSyntax.Role

    public init(range: NSRange, role: EditorSyntax.Role) {
        self.range = range
        self.role = role
    }
}

public struct CodeSyntaxSnapshot: Equatable, Sendable {
    public let source: String
    fileprivate let renderingSpans: [CodeSyntaxSpan]

    public init(source: String, spans: [CodeSyntaxSpan]) {
        let length = source.utf16.count
        let valid = spans.filter { span in
            let range = span.range
            return range.location >= 0 && range.location < length && range.length > 0
                && range.length <= length - range.location && Range(range, in: source) != nil
        }.sorted { first, second in first.range.location < second.range.location }
        self.source = source
        var active = Heap<Int>()
        var next = valid.startIndex
        var lower = valid.first?.range.location ?? length
        var resolved: [CodeSyntaxSpan] = []
        while lower < length {
            while next < valid.endIndex, valid[next].range.location == lower {
                active.insert(next)
                next += 1
            }
            while let top = active.max, valid[top].range.upperBound <= lower { _ = active.removeMax() }
            let nextStart = next < valid.endIndex ? valid[next].range.location : length
            guard let top = active.max else {
                lower = nextStart
                continue
            }
            let upper = min(nextStart, valid[top].range.upperBound)
            let role = valid[top].role
            if let last = resolved.last, last.role == role, last.range.upperBound == lower {
                resolved[resolved.count - 1] = CodeSyntaxSpan(range: NSRange(last.range.location..<upper), role: role)
            } else {
                resolved.append(CodeSyntaxSpan(range: NSRange(lower..<upper), role: role))
            }
            lower = upper
        }
        renderingSpans = resolved
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.source as NSString).isEqual(to: rhs.source) && lhs.renderingSpans == rhs.renderingSpans
    }
}

private struct CodeLineIndex {
    private(set) var starts = [0]
    private(set) var length = 0

    func lineIndex(at offset: Int) -> Int { max(starts.partitioningIndex { $0 > offset } - 1, 0) }

    mutating func update(_ text: NSString, edited: NSRange, changeInLength delta: Int) {
        guard edited.location != NSNotFound, text.length - delta == length else {
            starts = [0] + Self.lineBreaks(in: text, range: 0..<text.length)
            length = text.length
            return
        }
        let first = lineIndex(at: max(0, edited.location - 1))
        let previousEnd = edited.upperBound - delta
        let suffix = starts.partitioningIndex { $0 > min(length, previousEnd + 1) }
        let end = suffix == starts.endIndex ? text.length : starts[suffix] + delta
        let lower = starts[first]
        let updated = Self.lineBreaks(in: text, range: lower..<end)
        starts.replaceSubrange((first + 1)..<min(suffix + 1, starts.count), with: updated)
        if delta != 0 {
            for index in (first + 1 + updated.count)..<starts.count { starts[index] += delta }
        }
        length = text.length
    }

    private static func lineBreaks(in text: NSString, range: Range<Int>) -> [Int] {
        var breaks: [Int] = []
        unsafe text.enumerateSubstrings(in: NSRange(range), options: [.byLines, .substringNotRequired]) { _, line, enclosing, _ in
            if line.upperBound < enclosing.upperBound { breaks.append(enclosing.upperBound) }
        }
        return breaks
    }
}

private struct CodeAppearance {
    struct Inputs: Equatable {
        let syntax: EditorSyntax
        let palette: InterfacePalette
        let scheme: ColorScheme
        let contrast: ColorSchemeContrast
        let accent: Color.Resolved
        let font: Font
        let fontContext: Font.Context

        init(_ syntax: EditorSyntax, in environment: EnvironmentValues) {
            self.syntax = syntax
            palette = environment.interfaceTheme.colors
            scheme = environment.colorScheme
            contrast = environment.colorSchemeContrast
            accent = Color.accentColor.resolve(in: environment)
            font = environment.interfaceTheme.typography.code
            fontContext = environment.fontResolutionContext
        }
    }

    let inputs: Inputs
    let font: NSFont
    let canvas: NSColor
    let foreground: [EditorSyntax.Role: NSColor]
    let activeForeground: [EditorSyntax.Role: NSColor]
    let currentLine: NSColor
    let selection: NSColor
    let selectedText: NSColor
    let breakpoint: NSColor
    let activeBreakpoint: NSColor

    init(_ inputs: Inputs, in environment: EnvironmentValues) {
        self.inputs = inputs
        let palette = inputs.palette
        let syntax = inputs.syntax
        let background = Color(palette.opaque(palette.canvas, in: environment))
        let highlight = syntax.highlight(.currentLine, in: environment)
        let selected = Color(palette.opaque(syntax.highlight(.selection, in: environment), in: environment, over: background))
        func resolve(_ color: Color, or fallback: NSColor) -> NSColor {
            NSColor(cgColor: color.resolve(in: environment).cgColor) ?? fallback
        }
        func ink(on surface: Color) -> [EditorSyntax.Role: NSColor] {
            Dictionary(
                uniqueKeysWithValues: EditorSyntax.Role.allCases.map { role in
                    (role, resolve(syntax.foreground(for: role, in: environment, on: surface), or: .labelColor))
                }
            )
        }
        font = inputs.font.resolve(in: inputs.fontContext).ctFont as NSFont
        canvas = resolve(background, or: .textBackgroundColor)
        foreground = ink(on: background)
        activeForeground = ink(on: highlight)
        currentLine = resolve(highlight, or: .clear)
        selection = resolve(selected, or: .selectedTextBackgroundColor)
        selectedText = resolve(palette.foreground(palette.primary, on: selected, in: environment), or: .selectedTextColor)
        breakpoint = resolve(palette.foreground(palette.accent, on: background, in: environment, for: .graphic), or: .controlAccentColor)
        activeBreakpoint = resolve(palette.foreground(palette.accent, on: highlight, in: environment, for: .graphic), or: .controlAccentColor)
    }
}

// --- [SERVICES] --------------------------------------------------------------------------

private final class CodeTextView: BoundTextView {
    // --- [DOCUMENT]

    private let document = EditorDocument<String>(
        empty: "",
        read: \.string,
        replace: { editor, value in editor.string = value },
        source: \.self,
        equals: { first, second in (first as NSString).isEqual(to: second) },
    )

    func update(
        _ content: EditorSource<String>,
        selection: Binding<NSRange>?,
        editable: Bool,
        syntax: EditorSyntax,
        highlighting: CodeSyntaxSnapshot?,
        environment: EnvironmentValues,
    ) {
        document.content = content
        requestedSyntax = highlighting
        observeStorage()
        updateEditor(document, selection: selection, editable: editable) {
            let inputs = CodeAppearance.Inputs(syntax, in: environment)
            let appearanceChanged = codeAppearance?.inputs != inputs
            if appearanceChanged {
                let appearance = CodeAppearance(inputs, in: environment)
                codeAppearance = appearance
                backgroundColor = appearance.canvas
                insertionPointColor = appearance.foreground[.plain] ?? .textColor
                selectedTextAttributes = [.backgroundColor: appearance.selection, .foregroundColor: appearance.selectedText]
            }
            refreshLayout(appearanceChanged: appearanceChanged)
        }
    }

    override func editorDidChange() {
        refreshLayout()
        gutter?.needsDisplay = true
    }

    override func editorSelectionDidChange() { updateActiveLine() }

    override func disconnect() {
        super.disconnect()
        document.content = nil
        if let storageObserver { NotificationCenter.default.removeObserver(storageObserver) }
        storageObserver = nil
        windowObservers.removeAll()
        textLayoutManager?.renderingAttributesValidator = nil
    }

    // --- [LAYOUT]

    private(set) var codeAppearance: CodeAppearance?
    private var requestedSyntax: CodeSyntaxSnapshot?
    private var renderedSyntax: CodeSyntaxSnapshot?
    private var syntaxNeedsValidation = false
    private var lines = CodeLineIndex()
    private var storageObserver: (any NSObjectProtocol)?
    private var laidOutViewport: NSTextRange?
    private var viewportIsReady = false
    private var rulerLineCount = 0
    private var activeLine: Range<Int>?
    private var windowObservers: [NotificationCenter.ObservationToken] = []
    private var gutter: CodeLineRuler? { enclosingScrollView?.verticalRulerView as? CodeLineRuler }
    private var isActiveResponder: Bool {
        guard let window = unsafe self.window, window.isKeyWindow else { return false }
        return window.firstResponder === self
    }

    var lineCount: Int { lines.starts.count }

    func lineNumber(at offset: Int) -> Int { lines.lineIndex(at: offset) + 1 }

    private func observeStorage() {
        guard storageObserver == nil, let storage = textContentStorage?.textStorage else { return }
        lines.update(storage.mutableString, edited: NSRange(location: NSNotFound, length: 0), changeInLength: 0)
        storageObserver = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let storage = self.textContentStorage?.textStorage, storage.editedMask.contains(.editedCharacters) else { return }
                self.lines.update(storage.mutableString, edited: storage.editedRange, changeInLength: storage.changeInLength)
                self.viewportIsReady = false
                self.syntaxNeedsValidation = true
            }
        }
    }

    private func refreshLayout(appearanceChanged: Bool = false) {
        let marked = hasMarkedText()
        if let appearance = codeAppearance, !marked {
            if font != appearance.font { font = appearance.font }
            let plain = appearance.foreground[.plain] ?? .textColor
            if textColor != plain { textColor = plain }
        }
        if storageObserver == nil {
            lines.update(string as NSString, edited: NSRange(location: NSNotFound, length: 0), changeInLength: 0)
        }
        let matching: CodeSyntaxSnapshot? =
            if !marked, let requestedSyntax, !requestedSyntax.renderingSpans.isEmpty,
                (requestedSyntax.source as NSString).isEqual(to: string)
            {
                requestedSyntax
            } else {
                nil
            }
        let needsRendering = appearanceChanged || renderedSyntax != matching || (syntaxNeedsValidation && matching != nil)
        syntaxNeedsValidation = false
        if needsRendering {
            renderedSyntax = matching
            if let layout = textLayoutManager { layout.invalidateRenderingAttributes(for: layout.documentRange) }
            needsDisplay = true
        }
        if let appearance = codeAppearance, appearanceChanged || lineCount != rulerLineCount {
            rulerLineCount = lineCount
            gutter?.updateWidth(for: lineCount, font: appearance.font)
        }
        updateActiveLine()
    }

    func visitViewportLines(in area: CGRect, _ visit: (Int, Bool, Bool, CGRect) -> Bool) {
        guard viewportIsReady, let layout = textLayoutManager, let content = layout.textContentManager else { return }
        let viewport = laidOutViewport
        guard viewport != nil || layout.documentRange.isEmpty else { return }
        let documentEnd = layout.documentRange.endLocation
        let origin = textContainerOrigin
        layout.enumerateTextLayoutFragments(from: viewport?.location, options: [.ensuresExtraLineFragment]) { fragment in
            if let end = viewport?.endLocation {
                let comparison = fragment.rangeInElement.location.compare(end)
                if comparison == .orderedDescending || (comparison == .orderedSame && end.compare(documentEnd) != .orderedSame) { return false }
            }
            guard fragment.state == .layoutAvailable else { return true }
            let frame = fragment.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y)
            guard frame.minY < area.maxY else { return false }
            guard frame.maxY > area.minY else { return true }
            let start = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            guard start >= 0, start != NSNotFound else { return true }
            for line in fragment.textLineFragments {
                let rect = line.typographicBounds.offsetBy(dx: frame.minX, dy: frame.minY)
                if rect.minY >= area.maxY { break }
                if rect.maxY <= area.minY { continue }
                let offset = start + line.characterRange.location
                let number = lineNumber(at: offset)
                let lineStart = lines.starts[number - 1]
                if !visit(number, offset == lineStart, activeLine?.lowerBound == lineStart, rect) { return false }
            }
            return true
        }
    }

    override func textViewportLayoutControllerDidLayout(_ controller: NSTextViewportLayoutController) {
        super.textViewportLayoutControllerDidLayout(controller)
        laidOutViewport = controller.viewportRange
        viewportIsReady = true
        gutter?.needsDisplay = true
    }

    // --- [RENDERING]

    private func updateActiveLine(focused: Bool? = nil) {
        let position = selectedRange()
        let number = lineNumber(at: position.location)
        let start = lines.starts[number - 1]
        let end = number < lineCount ? lines.starts[number] : lines.length
        let next = isEditable && (focused ?? isActiveResponder) && position.length == 0 ? start..<end : nil
        guard activeLine != next else { return }
        let previous = activeLine
        activeLine = next
        if let layout = textLayoutManager, let content = layout.textContentManager {
            for range in [previous, next].compactMap({ offsets in offsets.flatMap(content.textRange(for:)) }) {
                layout.invalidateRenderingAttributes(for: range)
            }
        }
        needsDisplay = true
        gutter?.needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.removeAll()
        if let window = unsafe self.window, delegate != nil {
            let center = NotificationCenter.default
            windowObservers = [
                center.addObserver(of: window, for: .didBecomeKey) { [weak self] _ in self?.updateActiveLine() },
                center.addObserver(of: window, for: .didResignKey) { [weak self] _ in self?.updateActiveLine(focused: false) },
            ]
        }
        updateActiveLine()
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        updateActiveLine(focused: unsafe window?.isKeyWindow == true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        updateActiveLine(focused: false)
        return true
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard activeLine != nil, let appearance = codeAppearance else { return }
        appearance.currentLine.setFill()
        visitViewportLines(in: rect) { _, _, active, row in
            if active {
                CGRect(x: bounds.minX, y: row.minY, width: bounds.width, height: row.height).intersection(rect).fill()
            }
            return true
        }
    }

    func render(_ layout: NSTextLayoutManager, fragment: NSTextLayoutFragment) {
        guard !hasMarkedText(), let appearance = codeAppearance, let content = layout.textContentManager else { return }
        layout.setRenderingAttributes([:], for: fragment.rangeInElement)
        let origin = content.documentRange.location
        let lower = content.offset(from: origin, to: fragment.rangeInElement.location)
        let upper = content.offset(from: origin, to: fragment.rangeInElement.endLocation)
        guard lower >= 0, lower < upper, upper != NSNotFound else { return }
        let fragmentRange = lower..<upper
        let active = activeLine?.clamped(to: fragmentRange)
        func apply(_ color: NSColor?, to range: Range<Int>) {
            guard let color, let textRange = content.textRange(for: range) else { return }
            layout.addRenderingAttribute(.foregroundColor, value: color, for: textRange)
        }
        if let active { apply(appearance.activeForeground[.plain], to: active) }
        guard !syntaxNeedsValidation, let snapshot = renderedSyntax else { return }
        let spans = snapshot.renderingSpans
        let first = spans.partitioningIndex { span in span.range.upperBound > lower }
        for span in spans[first...].prefix(while: { span in span.range.location < upper }) {
            let overlap = (span.range.location..<span.range.upperBound).clamped(to: fragmentRange)
            apply(appearance.foreground[span.role], to: overlap)
            if let active { apply(appearance.activeForeground[span.role], to: overlap.clamped(to: active)) }
        }
    }
}

private final class CodeLineRuler: NSRulerView {
    // --- [DISPLAY]

    private var editor: CodeTextView? { clientView as? CodeTextView }
    var breakpoints: Binding<Set<Int>>?
    var isEnabled = true
    var allowsToggle: Bool { editor?.hasCurrentDocument == true && breakpoints != nil && isEnabled }

    func updateWidth(for lineCount: Int, font: NSFont) {
        let digits = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular)
        let count = max(2, String(lineCount).count)
        let width = ceil(CGFloat(count) * digits.maximumAdvancement.width + 22)
        if ruleThickness != width { ruleThickness = width }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let editor, let appearance = editor.codeAppearance else { return }
        appearance.canvas.setFill()
        rect.fill()
        let requestedStops = breakpoints?.wrappedValue ?? []
        let stops = if !requestedStops.isEmpty, editor.hasCommittedText { requestedStops } else { Set<Int>() }
        let font = NSFont.monospacedDigitSystemFont(ofSize: appearance.font.pointSize, weight: .regular)
        editor.visitViewportLines(in: editor.convert(rect, from: self)) { number, firstVisualLine, active, frame in
            let row = convert(frame, from: editor)
            if active {
                appearance.currentLine.setFill()
                CGRect(x: bounds.minX, y: row.minY, width: bounds.width, height: row.height).intersection(rect).fill()
            }
            guard firstVisualLine else { return true }
            let ink = (active ? appearance.activeForeground : appearance.foreground)[.lineNumber] ?? .secondaryLabelColor
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
            let value = number.formatted(.number.grouping(.never))
            let size = value.size(withAttributes: attributes)
            value.draw(at: CGPoint(x: bounds.maxX - size.width - 7, y: row.midY - size.height / 2), withAttributes: attributes)
            if stops.contains(number) {
                (active ? appearance.activeBreakpoint : appearance.breakpoint).setFill()
                NSBezierPath(ovalIn: CGRect(x: bounds.minX + 5, y: row.midY - 3, width: 6, height: 6)).fill()
            }
            return true
        }
    }

    // --- [ACTIONS]

    private func line(for event: NSEvent, in editor: CodeTextView) -> Int? {
        let point = editor.convert(event.locationInWindow, from: nil)
        let row = CGRect(x: point.x, y: point.y, width: 1, height: 1)
        var hit: Int?
        editor.visitViewportLines(in: row) { number, _, _, rect in
            if point.y >= rect.minY, point.y < rect.maxY { hit = number }
            return hit == nil
        }
        return hit
    }

    func toggleBreakpoint(_ position: (CodeTextView) -> Int?) -> Bool {
        guard isEnabled, let editor, let breakpoints else { return false }
        var stops = breakpoints.wrappedValue
        guard editor.hasCommittedText, let line = position(editor), (1...editor.lineCount).contains(line) else { return false }
        stops.formSymmetricDifference([line])
        breakpoints.wrappedValue = stops
        needsDisplay = true
        return breakpoints.wrappedValue.contains(line) == stops.contains(line)
    }

    override func mouseDown(with event: NSEvent) {
        if toggleBreakpoint({ editor in line(for: event, in: editor) }) { return }
        super.mouseDown(with: event)
    }
}

private final class CodeScrollView: NSScrollView {
    let editor = CodeTextView(usingTextLayoutManager: true)
    let gutter = CodeLineRuler(scrollView: nil, orientation: .verticalRuler)

    override init(frame: NSRect) {
        super.init(frame: frame)
        hasVerticalScroller = true
        borderType = .noBorder
        drawsBackground = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isSelectable = true
        editor.allowsUndo = false
        editor.usesFindBar = true
        editor.isIncrementalSearchingEnabled = true
        editor.smartInsertDeleteEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.inlinePredictionType = .no
        editor.mathExpressionCompletionType = .no
        editor.writingToolsBehavior = .none
        editor.textContainerInset = CGSize(width: 6, height: 5)
        editor.isVerticallyResizable = true
        editor.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.delegate = editor
        editor.textLayoutManager?.renderingAttributesValidator = { [weak editor] layout, fragment in
            editor?.render(layout, fragment: fragment)
        }
        documentView = editor
        gutter.clientView = editor
        gutter.reservedThicknessForMarkers = 0
        gutter.setAccessibilityElement(false)
        verticalRulerView = gutter
        hasVerticalRuler = true
        rulersVisible = true
        setWrapping(true)
    }

    required init?(coder _: NSCoder) { nil }

    override func tile() {
        super.tile()
        guard documentView === editor else { return }
        let viewport = contentSize
        let width = editor.isHorizontallyResizable ? max(editor.frame.width, viewport.width) : viewport.width
        let size = CGSize(width: width, height: max(editor.frame.height, viewport.height))
        if editor.minSize != viewport { editor.minSize = viewport }
        if editor.frame.size != size { editor.setFrameSize(size) }
    }

    func setWrapping(_ wraps: Bool) {
        hasHorizontalScroller = !wraps
        editor.isHorizontallyResizable = !wraps
        editor.autoresizingMask = wraps ? [.width] : []
        let container = editor.textLayoutManager?.textContainer
        container?.widthTracksTextView = wraps
        container?.size = CGSize(
            width: wraps ? max(contentSize.width - 2 * editor.textContainerInset.width, 1) : .greatestFiniteMagnitude,
            height: .greatestFiniteMagnitude,
        )
        tile()
    }
}

// --- [OPERATIONS] ------------------------------------------------------------------------

extension NSTextContentManager {
    fileprivate func textRange(for offsets: Range<Int>) -> NSTextRange? {
        guard !offsets.isEmpty,
            let start = location(documentRange.location, offsetBy: offsets.lowerBound),
            let end = location(start, offsetBy: offsets.count)
        else { return nil }
        return NSTextRange(location: start, end: end)
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct CodeEditor: View {
    private let title: LocalizedStringResource
    private let source: EditorSource<String>
    private let selection: Binding<NSRange>?
    private let breakpoints: Binding<Set<Int>>?
    private let wraps: Bool
    private let syntax: EditorSyntax
    private let highlighting: CodeSyntaxSnapshot?

    public init(
        _ title: LocalizedStringResource,
        text: EditableField<String>,
        selection: Binding<NSRange>? = nil,
        oneBasedBreakpoints: Binding<Set<Int>>? = nil,
        wraps: Bool = false,
        syntax: EditorSyntax = .init(),
        highlighting: CodeSyntaxSnapshot? = nil,
    ) {
        self.init(
            title,
            source: .document(text),
            selection: selection,
            breakpoints: oneBasedBreakpoints,
            wraps: wraps,
            syntax: syntax,
            highlighting: highlighting,
        )
    }

    public init(
        _ title: LocalizedStringResource,
        text: String,
        selection: Binding<NSRange>? = nil,
        oneBasedBreakpoints: Binding<Set<Int>>? = nil,
        wraps: Bool = false,
        syntax: EditorSyntax = .init(),
        highlighting: CodeSyntaxSnapshot? = nil,
    ) {
        self.init(
            title,
            source: .readOnly(text),
            selection: selection,
            breakpoints: oneBasedBreakpoints,
            wraps: wraps,
            syntax: syntax,
            highlighting: highlighting,
        )
    }

    private init(
        _ title: LocalizedStringResource,
        source: EditorSource<String>,
        selection: Binding<NSRange>?,
        breakpoints: Binding<Set<Int>>?,
        wraps: Bool,
        syntax: EditorSyntax,
        highlighting: CodeSyntaxSnapshot?,
    ) {
        self.title = title
        self.source = source
        self.selection = selection
        self.breakpoints = breakpoints
        self.wraps = wraps
        self.syntax = syntax
        self.highlighting = highlighting
    }

    public var body: some View {
        let text = source.value
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button(LocalizedStringResource("Copy code", bundle: #bundle), systemImage: "document.on.document") {
                    guard let text = source.value, !text.isEmpty else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(text?.isEmpty ?? true)
            }
            Surface(configuration: self, text: text)
                .id(source.id)
        }
    }
}

extension CodeEditor {
    private struct Surface: NSViewRepresentable {
        let configuration: CodeEditor
        let text: String?

        func makeNSView(context _: Context) -> CodeScrollView { CodeScrollView() }

        func updateNSView(_ scroll: CodeScrollView, context: Context) {
            let environment = context.environment
            let editor = scroll.editor
            let gutter = scroll.gutter
            var localized = configuration.title
            localized.locale = environment.locale
            editor.setAccessibilityLabel(String(localized: localized))
            if scroll.hasHorizontalScroller == configuration.wraps { scroll.setWrapping(configuration.wraps) }
            editor.update(
                configuration.source,
                selection: configuration.selection,
                editable: text != nil && configuration.source.field != nil && environment.isEnabled,
                syntax: configuration.syntax,
                highlighting: configuration.highlighting,
                environment: environment,
            )
            gutter.breakpoints = configuration.breakpoints
            gutter.isEnabled = environment.isEnabled
            gutter.needsDisplay = true
            editor.setAccessibilityCustomActions(
                gutter.allowsToggle
                    ? [
                        NSAccessibilityCustomAction(
                            name: String(localized: "Toggle Breakpoint", bundle: .module, locale: environment.locale)
                        ) { [weak gutter] in
                            gutter?.toggleBreakpoint { editor in editor.lineNumber(at: editor.selectedRange().location) } ?? false
                        }
                    ] : nil
            )
        }

        static func dismantleNSView(_ scroll: CodeScrollView, coordinator _: ()) {
            scroll.gutter.breakpoints = nil
            scroll.editor.disconnect()
        }
    }
}
