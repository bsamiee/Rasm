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

@MemberwiseInit(.public) public struct TextAssistance: Hashable, Sendable {
    public static let prose = Self(substitutes: false)
    public static let source = Self(
        corrects: false, substitutes: false, checksSpelling: false, completes: false, spacesPastedWords: false, detectsLinks: false, writingTools: .none, rewritesAsPlainText: true)

    public var corrects = true
    public var substitutes = true
    public var checksSpelling = true
    public var completes = true
    public var spacesPastedWords = true
    public var detectsLinks = false
    public var writingTools: NSWritingToolsBehavior = .default
    public var rewritesAsPlainText = false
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

struct EditorParkingState: Equatable, Sendable {
    private(set) var isParked: Bool = false
    private(set) var needsRestyle: Bool = false
    private(set) var needsGutterRefresh: Bool = false

    mutating func setParked(_ parked: Bool) -> (flushRestyle: Bool, flushGutter: Bool) {
        isParked = parked
        return parked ? (false, false) : (exchange(&needsRestyle, with: false), exchange(&needsGutterRefresh, with: false))
    }

    mutating func requestRestyle() -> Bool {
        needsRestyle = needsRestyle || isParked
        return !isParked
    }

    mutating func requestGutterRefresh() -> Bool {
        needsGutterRefresh = needsGutterRefresh || isParked
        return !isParked
    }
}

final class CodeLineGutterView: NSView {
    private struct WidthKey: Equatable {
        let digits: Int
        let fontSize: CGFloat
        let minimumWidth: CGFloat
        let horizontalPadding: CGFloat
    }

    private struct DrawPalette {
        let background: NSColor
        let divider: NSColor
        let lineNumber: NSColor
        let activeNumber: NSColor
        let currentLine: NSColor
        let breakpoint: NSColor
        let diff: [CodeDiffMarker: NSColor]
    }

    weak var textView: NSTextView?
    var lineIndex = CodeLineIndex()
    var resolvedTheme: ResolvedSyntaxTheme? { didSet { refreshPalette() } }
    var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular) { didSet { cachedWidth = nil } }
    var activeLineIndex: Int? = 0
    var diffMarkers: [Int: CodeDiffMarker] = [:]
    var breakpoints: Binding<Set<Int>>?
    var canToggleBreakpoints = true
    var folds = Set<Range<Int>>() { didSet { refreshFoldStarts() } }
    var unfold: (@MainActor (Range<Int>) -> Void)?
    var metrics = EditorMetrics.standard { didSet { cachedWidth = nil } }
    var isRightToLeft = false { didSet { paragraphStyle.alignment = isRightToLeft ? .left : .right } }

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
        let key = WidthKey(digits: digits, fontSize: font.pointSize, minimumWidth: metrics.gutterMinimumWidth, horizontalPadding: metrics.gutterHorizontalPadding)
        let width: CGFloat
        switch cachedWidth {
        case let cached? where cached.key == key: width = cached.width
        default:
            let digitWidth = ceil(("8" as NSString).size(withAttributes: [.font: font]).width)
            width = max(metrics.gutterMinimumWidth, CGFloat(digits) * digitWidth + metrics.gutterHorizontalPadding)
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
                let activeBreakpoints = breakpoints?.wrappedValue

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
                            switch line == activeLineIndex ? palette.currentLine : nil {
                            case let color?:
                                color.setFill()
                                let highlightX = isRightToLeft ? 1 : CGFloat(0)
                                NSRect(x: highlightX, y: yInGutter, width: max(0, bounds.width - 1), height: frame.height).fill()
                            case nil: break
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

                            switch activeBreakpoints?.contains(line + 1) == true ? palette.breakpoint : nil {
                            case let ink?:
                                ink.setFill()
                                let dotX = isRightToLeft ? bounds.width - dotSize - 4 : 4
                                NSBezierPath(ovalIn: NSRect(x: dotX, y: yInGutter + max(0, (frame.height - dotSize) / 2), width: dotSize, height: dotSize)).fill()
                            case nil: break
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
        drawPalette = resolvedTheme.map { theme in
            DrawPalette(
                background: NSColor(theme.gutterBackground.swiftUIColor), divider: NSColor(theme.gutterDivider.swiftUIColor), lineNumber: NSColor(theme[.lineNumber].swiftUIColor),
                activeNumber: NSColor(theme[.plain].swiftUIColor), currentLine: NSColor(theme[.currentLine].swiftUIColor), breakpoint: NSColor(theme[.diagnosticError].swiftUIColor),
                diff: Dictionary(uniqueKeysWithValues: CodeDiffMarker.allCases.map { marker in (marker, NSColor(theme[marker.highlight].swiftUIColor)) }))
        }
    }

    private func refreshFoldStarts() {
        foldStarts = folds.reduce(into: [Int: Range<Int>]()) { lookup, fold in
            switch lookup[fold.lowerBound] {
            case let existing? where existing.upperBound >= fold.upperBound: break
            default: lookup[fold.lowerBound] = fold
            }
        }
    }

    // --- [INPUT]

    override func mouseDown(with event: NSEvent) {
        let toggled =
            textView.flatMap { textView in
                let point = textView.convert(event.locationInWindow, from: nil)
                let origin = textView.textContainerOrigin
                let location = CGPoint(x: 0, y: point.y - origin.y)
                return textView.textLayoutManager.flatMap { manager in
                    manager.textLayoutFragment(for: location).flatMap { fragment in
                        manager.textContentManager.map { content in
                            let offset = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
                            let line = lineIndex.lineIndex(atUTF16Offset: offset)
                            let end = lineIndex.lineRange(forLine: line).upperBound
                            let gutterPoint = convert(event.locationInWindow, from: nil)
                            let disclosure = isRightToLeft ? gutterPoint.x <= bounds.minX + 24 : gutterPoint.x >= bounds.maxX - 24
                            let fold = foldStarts[end]
                            switch (disclosure, fold) {
                            case (true, let fold?):
                                unfold?(fold)
                                return true
                            default: return toggleBreakpoint(atLine: line)
                            }
                        }
                    }
                }
            } ?? false
        switch toggled {
        case false: super.mouseDown(with: event)
        case true: ()
        }
    }

    func toggleBreakpoint(atLine line: Int) -> Bool {
        (canToggleBreakpoints ? breakpoints : nil).map { breakpoints in
            breakpoints.wrappedValue.formSymmetricDifference([line + 1])
            needsDisplay = true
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
    private var header = Visibility.hidden
    private var onFind: (@MainActor () -> Void)?
    private var onSelectionChange: (@MainActor ([NSRange], [CodeLinePosition]) -> Void)?

    @Environment(\.theme) private var theme
    @State private var held = EditorSession(document: EditorDocument(.source("")))

    public init(
        _ title: LocalizedStringResource, session: EditorSession, highlight: CodeHighlighter? = nil, configuration: CodeEditorConfiguration = CodeEditorConfiguration(),
        diffMarkers: [Int: CodeDiffMarker] = [:], findQuery: Binding<FindQuery>? = nil, breakpoints: Binding<Set<Int>>? = nil, scrollToken: ScrollToken? = nil, header: Visibility = .hidden,
        onFind: (@MainActor () -> Void)? = nil, onSelectionChange: (@MainActor ([NSRange], [CodeLinePosition]) -> Void)? = nil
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
        self.scrollToken = scrollToken
        self.onFind = onFind
        self.onSelectionChange = onSelectionChange
    }

    public init(_ title: LocalizedStringResource, text: Binding<String>, highlight: CodeHighlighter? = nil, configuration: CodeEditorConfiguration = CodeEditorConfiguration()) {
        self.title = title
        given = nil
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
                        return NSPasteboard.general.setString(session.document.content.string, forType: .string)
                    }
                }
            case .hidden: EmptyView()
            }
            EditorHost(
                title: title, session: session, presentation: session.presentation, mode: .code(highlight), configuration: configuration, diffMarkers: diffMarkers, findQuery: findQuery?.wrappedValue,
                findBinding: findQuery, breakpoints: breakpoints, scrollToken: scrollToken, onFind: onFind, onSelectionChange: onSelectionChange
            ).accessibilityTextContentType(.sourceCode)
        }.windowFocusScope().onChange(of: text?.wrappedValue, initial: true) { _, text in text.map { text in held.document.replace(with: .source(text)) } }.onChange(of: held.document.revision) {
            let edited = held.document.content.string
            text.flatMap { text in text.wrappedValue == edited ? nil : text }?.wrappedValue = edited
        }
    }
}
