public import AppKit
internal import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum CodeDiffMarker: Hashable, CaseIterable, Sendable {
    case addition
    case removal
    case modification

    var highlight: SyntaxHighlight {
        switch self {
        case .addition: .addition
        case .removal: .removal
        case .modification: .modification
        }
    }

    func path(in rect: CGRect, pointsLeft: Bool) -> NSBezierPath {
        let path = NSBezierPath()
        switch self {
        case .addition: path.appendRect(rect)
        case .modification:
            stride(from: rect.minY, to: rect.maxY, by: max(1, rect.width * 2)).forEach { y in path.appendRect(CGRect(x: rect.minX, y: y, width: rect.width, height: min(rect.width, rect.maxY - y))) }
        case .removal:
            let (base, tip) = pointsLeft ? (rect.maxX, rect.maxX - rect.width * 2) : (rect.minX, rect.minX + rect.width * 2)
            path.move(to: CGPoint(x: base, y: rect.maxY - rect.width * 2))
            path.line(to: CGPoint(x: tip, y: rect.maxY - rect.width))
            path.line(to: CGPoint(x: base, y: rect.maxY))
            path.close()
        }
        return path
    }
}

public struct CodeEditorConfiguration: Equatable, Hashable, Sendable {
    public var showsLineNumbers: Bool
    public var wrapsLines: Bool
    public var highlightsCurrentLine: Bool
    public var isEditable: Bool
    public var tabWidth: Int
    public var indentation: Indentation
    public var fontSize: CGFloat?
    public var assistance: TextAssistance
    public var writingDirection: LayoutDirection?

    public init(
        showsLineNumbers: Bool = true, wrapsLines: Bool = false, highlightsCurrentLine: Bool = true, isEditable: Bool = true, tabWidth: Int = 4, indentation: Indentation = .automatic,
        fontSize: CGFloat? = nil, assistance: TextAssistance = .source, writingDirection: LayoutDirection? = nil
    ) {
        self.showsLineNumbers = showsLineNumbers
        self.wrapsLines = wrapsLines
        self.highlightsCurrentLine = highlightsCurrentLine
        self.isEditable = isEditable
        self.tabWidth = max(1, tabWidth)
        self.indentation = indentation
        self.fontSize = fontSize
        self.assistance = assistance
        self.writingDirection = writingDirection
    }
}

final class CodeLineGutterView: NSView {
    private struct WidthKey: Equatable {
        let digits: Int
        let fontSize: CGFloat
        let minimumWidth: CGFloat
        let horizontalPadding: CGFloat
        let diagnosticWidth: CGFloat
    }

    private struct DrawPalette {
        let background: NSColor
        let divider: NSColor
        let lineNumber: NSColor
        let activeNumber: NSColor
        let currentLine: NSColor
        let breakpoint: NSColor
        let diff: [CodeDiffMarker: NSColor]
        let symbols: [CodeDiagnostic.Severity: NSImage]
    }

    weak var textView: NSTextView?
    var lineIndex = CodeLineIndex() { didSet { needsDisplay = true } }
    var resolvedTheme: ResolvedSyntaxTheme? { didSet { (oldValue == resolvedTheme ? nil : self)?.refreshPalette() } }
    @Invalidating(.display) var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
    @Invalidating(.display) var activeLineIndex: Int? = 0
    @Invalidating(.display) var diffMarkers: [Int: CodeDiffMarker] = [:]
    @Invalidating(.display) var breakpointLines: Set<Int> = []
    @Invalidating(.display) var metrics = EditorMetrics.standard
    @Invalidating(.display) var diagnostics: [CodeDiagnostic] = []
    var breakpoints: Binding<Set<Int>>? { didSet { breakpointLines = breakpoints?.wrappedValue ?? [] } }
    var canToggleBreakpoints = true
    var folds = Set<Range<Int>>() { didSet { (oldValue == folds ? nil : self)?.refreshFoldStarts() } }
    var unfold: (@MainActor (Range<Int>) -> Void)?
    var isRightToLeft = false {
        didSet {
            paragraphStyle.alignment = isRightToLeft ? .left : .right
            needsDisplay = true
        }
    }

    private var cachedWidth: (key: WidthKey, width: CGFloat)?
    private var foldStarts: [Int: Range<Int>] = [:]
    private var drawPalette: DrawPalette?
    private let paragraphStyle: NSMutableParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        return style
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        setAccessibilityElement(false)
    }

    required init?(coder _: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override var fittingSize: NSSize {
        let digits = max(2, String(max(1, lineIndex.lineCount)).count)
        let key = WidthKey(
            digits: digits, fontSize: font.pointSize, minimumWidth: metrics.gutterMinimumWidth, horizontalPadding: metrics.gutterHorizontalPadding,
            diagnosticWidth: diagnostics.isEmpty ? 0 : metrics.gutterDiagnosticSize + 4)
        let width: CGFloat
        switch cachedWidth {
        case let cached? where cached.key == key: width = cached.width
        default:
            let digitWidth = ceil(("8" as NSString).size(withAttributes: [.font: font]).width)
            width = max(metrics.gutterMinimumWidth, CGFloat(digits) * digitWidth + metrics.gutterHorizontalPadding + key.diagnosticWidth)
            cachedWidth = (key, width)
        }
        return NSSize(width: width, height: NSView.noIntrinsicMetric)
    }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? { [] }

    // --- [DRAWING]

    override func draw(_ dirtyRect: NSRect) {
        switch drawPalette {
        case let palette?:
            palette.background.setFill()
            dirtyRect.fill()
            palette.divider.setFill()
            let dividerX = isRightToLeft ? bounds.minX : bounds.maxX - 1
            NSRect(x: dividerX, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()

            switch (textView, textView?.textLayoutManager, textView?.textLayoutManager?.textContentManager) {
            case (let textView?, let manager?, let content?):
                let scrollOffsetY = textView.enclosingScrollView?.contentView.bounds.minY ?? 0
                let insetTop = textView.textContainerOrigin.y
                let visible = (scrollOffsetY - 40)...(scrollOffsetY + bounds.height + 40)
                let markerWidth = metrics.gutterDiffMarkerWidth
                let dotSize = metrics.gutterBreakpointDiameter
                let activeAttributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: palette.activeNumber, .paragraphStyle: paragraphStyle]
                let normalAttributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: palette.lineNumber, .paragraphStyle: paragraphStyle]
                let severities = Dictionary(diagnostics.map { diagnostic in (lineIndex.lineIndex(atUTF16Offset: diagnostic.range.location), diagnostic.severity) }, uniquingKeysWith: max)

                let start =
                    manager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, visible.lowerBound - insetTop)))?.rangeInElement.location ?? manager.textViewportLayoutController.viewportRange?.location
                switch start {
                case let start?:
                    _ = manager.enumerateTextLayoutFragments(from: start, options: [.ensuresExtraLineFragment]) { fragment in
                        let frame = fragment.layoutFragmentFrame
                        let y = frame.minY + insetTop
                        switch y {
                        case let y where y > visible.upperBound: return false
                        case let y where y + frame.height < visible.lowerBound: return true
                        default:
                            let offset = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
                            let line = lineIndex.lineIndex(atUTF16Offset: offset)
                            let yInGutter = y - scrollOffsetY
                            switch line == activeLineIndex {
                            case true:
                                palette.currentLine.setFill()
                                let highlightX = isRightToLeft ? 1 : CGFloat(0)
                                NSRect(x: highlightX, y: yInGutter, width: max(0, bounds.width - 1), height: frame.height).fill()
                            case false: ()
                            }
                            switch diffMarkers[line + 1] {
                            case let marker?:
                                palette.diff[marker]?.setFill()
                                let markerX = isRightToLeft ? 1 : bounds.width - markerWidth - 1
                                marker.path(in: NSRect(x: markerX, y: yInGutter + 1, width: markerWidth, height: max(2, frame.height - 2)), pointsLeft: !isRightToLeft).fill()
                            case nil: break
                            }
                            let folded = foldStarts[lineIndex.lineRange(forLine: line).upperBound] != nil
                            let label = (isRightToLeft ? "\(folded ? "◂ " : "")\(line + 1)" : "\(line + 1)\(folded ? " ▸" : "")") as NSString
                            let textX: CGFloat = isRightToLeft ? 8 : 4
                            label.draw(
                                in: NSRect(x: textX, y: yInGutter, width: max(0, bounds.width - 12), height: frame.height),
                                withAttributes: line == activeLineIndex ? activeAttributes : normalAttributes)

                            let size = metrics.gutterDiagnosticSize
                            let symbolX = isRightToLeft ? bounds.width - dotSize - 6 - size : dotSize + 6
                            severities[line].flatMap { severity in palette.symbols[severity] }?.draw(
                                in: NSRect(x: symbolX, y: yInGutter + max(0, (frame.height - size) / 2), width: size, height: size))

                            switch breakpointLines.contains(line + 1) {
                            case true:
                                palette.breakpoint.setFill()
                                let dotX = isRightToLeft ? bounds.width - dotSize - 4 : 4
                                NSBezierPath(ovalIn: NSRect(x: dotX, y: yInGutter + max(0, (frame.height - dotSize) / 2), width: dotSize, height: dotSize)).fill()
                            case false: ()
                            }
                            return true
                        }
                    }
                case nil: break
                }
            case (nil, _, _), (_, nil, _), (_, _, nil): break
            }
        case nil: break
        }
    }

    private func refreshPalette() {
        needsDisplay = true
        drawPalette = resolvedTheme.map { theme in
            DrawPalette(
                background: NSColor(theme.gutterBackground.swiftUIColor), divider: NSColor(theme.gutterDivider.swiftUIColor), lineNumber: NSColor(theme[.lineNumber].swiftUIColor),
                activeNumber: NSColor(theme[.plain].swiftUIColor), currentLine: NSColor(theme[.currentLine].swiftUIColor), breakpoint: NSColor(theme[.diagnosticError].swiftUIColor),
                diff: Dictionary(uniqueKeysWithValues: CodeDiffMarker.allCases.map { marker in (marker, NSColor(theme[marker.highlight].swiftUIColor)) }),
                symbols: Dictionary(uniqueKeysWithValues: CodeDiagnostic.Severity.allCases.compactMap { severity in severity.image(in: theme).map { image in (severity, image) } }))
        }
    }

    private func refreshFoldStarts() {
        needsDisplay = true
        foldStarts = folds.reduce(into: [Int: Range<Int>]()) { lookup, fold in
            switch lookup[fold.lowerBound] {
            case let existing? where existing.upperBound >= fold.upperBound: break
            default: lookup[fold.lowerBound] = fold
            }
        }
    }

    // --- [INPUT]

    func line(at point: NSPoint) -> Int? {
        textView.flatMap { textView in
            let y = textView.convert(point, from: self).y - textView.textContainerOrigin.y
            return textView.textLayoutManager.flatMap { manager in
                manager.textLayoutFragment(for: CGPoint(x: 0, y: y)).flatMap { fragment in
                    manager.textContentManager.map { content in lineIndex.lineIndex(atUTF16Offset: content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)) }
                }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let line = line(at: point)
        let isDisclosure = isRightToLeft ? point.x <= bounds.minX + 24 : point.x >= bounds.maxX - 24
        let fold = line.flatMap { line in foldStarts[lineIndex.lineRange(forLine: line).upperBound] }
        switch (line, isDisclosure, fold) {
        case (_, true, let fold?): unfold?(fold)
        case (let line?, _, _) where toggleBreakpoint(atLine: line): ()
        default: super.mouseDown(with: event)
        }
    }

    func toggleBreakpoint(atLine line: Int) -> Bool {
        (canToggleBreakpoints ? breakpoints : nil).map { breakpoints in
            breakpoints.wrappedValue.formSymmetricDifference([line + 1])
            breakpointLines = breakpoints.wrappedValue
            return true
        } ?? false
    }
}

public struct CodeEditor: View {
    private let title: LocalizedStringResource
    private let given: EditorSession?
    private let text: Binding<String>?
    private let highlight: CodeHighlighter?
    private let configuration: CodeEditorConfiguration
    private var diffMarkers: [Int: CodeDiffMarker] = [:]
    private var findQuery: Binding<FindQuery>?
    private var breakpoints: Binding<Set<Int>>?
    private var scrollToken: ScrollToken?
    private var prompt: LocalizedStringResource?
    private var header = Visibility.hidden
    private var onFind: (@MainActor () -> Void)?
    private var onSelectionChange: (@MainActor ([NSRange], [CodeLinePosition]) -> Void)?

    @Environment(\.theme) private var theme
    @State private var held = EditorSession(document: EditorDocument())

    public init(
        _ title: LocalizedStringResource, session: EditorSession, highlight: CodeHighlighter? = nil, configuration: CodeEditorConfiguration = CodeEditorConfiguration(),
        diffMarkers: [Int: CodeDiffMarker] = [:], findQuery: Binding<FindQuery>? = nil, breakpoints: Binding<Set<Int>>? = nil, prompt: LocalizedStringResource? = nil, scrollToken: ScrollToken? = nil,
        header: Visibility = .hidden, onFind: (@MainActor () -> Void)? = nil, onSelectionChange: (@MainActor ([NSRange], [CodeLinePosition]) -> Void)? = nil
    ) {
        self.title = title
        given = session
        text = nil
        self.header = header
        self.highlight = highlight
        self.configuration = configuration
        self.diffMarkers = diffMarkers
        self.findQuery = findQuery
        self.breakpoints = breakpoints
        self.prompt = prompt
        self.scrollToken = scrollToken
        self.onFind = onFind
        self.onSelectionChange = onSelectionChange
    }

    public init(
        _ title: LocalizedStringResource, text: Binding<String>, highlight: CodeHighlighter? = nil, configuration: CodeEditorConfiguration = CodeEditorConfiguration(),
        prompt: LocalizedStringResource? = nil
    ) {
        self.title = title
        given = nil
        self.prompt = prompt
        self.text = text
        self.highlight = highlight
        self.configuration = configuration
    }

    private var session: EditorSession { given ?? held }

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch header {
            case .visible, .automatic:
                HStack {
                    Text(title).font(theme.typography.headline)
                    Spacer(minLength: 0)
                    CopyFeedbackButton(Text("Copy code", bundle: .module)) {
                        NSPasteboard.general.clearContents()
                        return NSPasteboard.general.setString(session.document.text, forType: .string)
                    }
                }
            case .hidden: EmptyView()
            }
            EditorHost(
                title: title, session: session, presentation: session.presentation, mode: .code(highlight), configuration: configuration, diffMarkers: diffMarkers, findQuery: findQuery,
                prompt: prompt, breakpoints: breakpoints, scrollToken: scrollToken, onFind: onFind
            ).accessibilityTextContentType(.sourceCode)
        }.windowFocusScope().onChange(of: text?.wrappedValue, initial: true) { _, text in text.map { text in held.document.replace(with: text) } }.onChange(of: held.document.revision) {
            let edited = held.document.text
            text.flatMap { text in text.wrappedValue == edited ? nil : text }?.wrappedValue = edited
        }.onChange(of: session.selectedRanges) { _, ranges in onSelectionChange?(ranges, ranges.map { range in session.document.lineIndex.position(atUTF16Offset: range.location) }) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CodeDiagnostic.Severity {
    fileprivate func image(in theme: ResolvedSyntaxTheme) -> NSImage? {
        NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(.init(paletteColors: [NSColor(color(in: theme).swiftUIColor)]))
    }
}
