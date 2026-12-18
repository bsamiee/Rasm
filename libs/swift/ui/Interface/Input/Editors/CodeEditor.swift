internal import AppKit
internal import Color
public import Foundation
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
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CodeEditorConfiguration: Equatable, Hashable, Sendable {
    public var showsLineNumbers: Bool
    public var wrapsLines: Bool
    public var highlightsCurrentLine: Bool
    public var isEditable: Bool
    public var tabWidth: Int
    public var fontSize: CGFloat
    public var writingDirection: LayoutDirection?

    public init(
        showsLineNumbers: Bool = true, wrapsLines: Bool = false, highlightsCurrentLine: Bool = true, isEditable: Bool = true, tabWidth: Int = 4, fontSize: CGFloat = 13,
        writingDirection: LayoutDirection? = nil
    ) {
        self.showsLineNumbers = showsLineNumbers
        self.wrapsLines = wrapsLines
        self.highlightsCurrentLine = highlightsCurrentLine
        self.isEditable = isEditable
        self.tabWidth = max(1, tabWidth)
        self.fontSize = fontSize.isFinite ? max(8, fontSize) : 13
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

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class CodeLineGutterView: NSView {
    // --- [STATE]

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
        let currentLine: NSColor?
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

    override var isFlipped: Bool { true }

    override var fittingSize: NSSize {
        let digits = max(2, String(max(1, lineIndex.lineCount)).count)
        let key = WidthKey(digits: digits, fontSize: font.pointSize, minimumWidth: metrics.gutterMinimumWidth, horizontalPadding: metrics.gutterHorizontalPadding)
        let width: CGFloat =
            switch cachedWidth {
            case let cached? where cached.key == key: cached.width
            default:
                let digitWidth = ceil(("8" as NSString).size(withAttributes: [.font: font]).width)
                let computed = max(metrics.gutterMinimumWidth, CGFloat(digits) * digitWidth + metrics.gutterHorizontalPadding)
                cachedWidth = (key, computed)
                return NSSize(width: computed, height: NSView.noIntrinsicMetric)
            }
        return NSSize(width: width, height: NSView.noIntrinsicMetric)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder _: NSCoder) { nil }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? { [] }

    private func refreshFoldStarts() {
        foldStarts = folds.reduce(into: [Int: Range<Int>]()) { lookup, fold in
            switch lookup[fold.lowerBound] {
            case let existing? where existing.upperBound >= fold.upperBound: break
            default: lookup[fold.lowerBound] = fold
            }
        }
    }

    private func refreshPalette() {
        drawPalette = resolvedTheme.map { theme in
            DrawPalette(
                background: NSColor(cgColor: theme.gutterBackground.cgColor) ?? .controlBackgroundColor,
                divider: NSColor(cgColor: theme.gutterDivider.cgColor) ?? .separatorColor,
                lineNumber: NSColor(cgColor: theme[.lineNumber].cgColor) ?? .secondaryLabelColor,
                activeNumber: NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor,
                currentLine: NSColor(cgColor: theme[.currentLine].cgColor),
                breakpoint: NSColor(cgColor: theme[.diagnosticError].cgColor) ?? .systemRed,
                diff: Dictionary(uniqueKeysWithValues: CodeDiffMarker.allCases.compactMap { marker in NSColor(cgColor: theme[marker.highlight].cgColor).map { (marker, $0) } }))
        }
    }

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
                            switch diffMarkers[line].flatMap({ palette.diff[$0] }) {
                            case let color?:
                                color.setFill()
                                let markerX = isRightToLeft ? 1 : bounds.width - markerWidth - 1
                                NSRect(x: markerX, y: yInGutter + 1, width: markerWidth, height: max(2, frame.height - 2)).fill()
                            case nil: break
                            }
                            let folded = foldStarts[lineIndex.lineRange(forLine: line).upperBound] != nil
                            let label = (isRightToLeft ? "\(folded ? "◂ " : "")\(line + 1)" : "\(line + 1)\(folded ? " ▸" : "")") as NSString
                            let textX: CGFloat = isRightToLeft ? 8 : 4
                            label.draw(in: NSRect(x: textX, y: yInGutter, width: max(0, bounds.width - 12), height: frame.height), withAttributes: line == activeLineIndex ? activeAttributes : normalAttributes)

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

    func toggleBreakpoint(atLine line: Int) -> Bool {
        (canToggleBreakpoints ? breakpoints : nil).map { breakpoints in
            breakpoints.wrappedValue.formSymmetricDifference([line + 1])
            needsDisplay = true
            return true
        } ?? false
    }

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
                            switch disclosure ? fold : nil {
                            case let fold?:
                                unfold?(fold)
                                return true
                            case nil: return toggleBreakpoint(atLine: line)
                            }
                        }
                    }
                }
            } ?? false
        switch toggled ? nil : event {
        case let event?: super.mouseDown(with: event)
        case nil: break
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct CodeEditor: View {
    private let title: LocalizedStringResource
    private let session: EditorSession
    private let highlight: CodeHighlighter?
    private let configuration: CodeEditorConfiguration
    private let diffMarkers: [Int: CodeDiffMarker]
    private let findQuery: FindQuery?
    private let breakpoints: Binding<Set<Int>>?
    private let scrollToken: ScrollToken?
    private let onSelectionChange: (@MainActor ([NSRange], [CodeLinePosition]) -> Void)?
    private let header: Visibility
    @Environment(\.theme) private var theme

    public init(
        _ title: LocalizedStringResource, session: EditorSession, highlight: CodeHighlighter? = nil, configuration: CodeEditorConfiguration = CodeEditorConfiguration(),
        diffMarkers: [Int: CodeDiffMarker] = [:], findQuery: FindQuery? = nil, breakpoints: Binding<Set<Int>>? = nil, scrollToken: ScrollToken? = nil, header: Visibility = .hidden,
        onSelectionChange: (@MainActor ([NSRange], [CodeLinePosition]) -> Void)? = nil
    ) {
        self.title = title
        self.header = header
        self.session = session
        self.highlight = highlight
        self.configuration = configuration
        self.diffMarkers = diffMarkers
        self.findQuery = findQuery
        self.breakpoints = breakpoints
        self.scrollToken = scrollToken
        self.onSelectionChange = onSelectionChange
    }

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
                title: title, session: session, presentation: session.presentation, mode: .code(highlight), configuration: configuration, diffMarkers: diffMarkers, findQuery: findQuery,
                breakpoints: breakpoints, scrollToken: scrollToken, onSelectionChange: onSelectionChange)
        }.windowFocusScope()
    }
}
