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

    weak var textView: NSTextView?
    var lineIndex = CodeLineIndex()
    var resolvedTheme: ResolvedSyntaxTheme?
    var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
    var activeLineIndex: Int? = 0
    var diffMarkers: [Int: CodeDiffMarker] = [:]
    var breakpoints: Binding<Set<Int>>?
    var canToggleBreakpoints = true
    var folds = Set<Range<Int>>()
    var unfold: (@MainActor (Range<Int>) -> Void)?

    override var isFlipped: Bool { true }

    override var fittingSize: NSSize {
        let digits = max(2, String(max(1, lineIndex.lineCount)).count)
        let digitWidth = ceil(("8" as NSString).size(withAttributes: [.font: font]).width)
        let width = max(38, CGFloat(digits) * digitWidth + 20)
        return NSSize(width: width, height: NSView.noIntrinsicMetric)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { nil }

    // --- [DRAWING]

    override func draw(_ dirtyRect: NSRect) {
        resolvedTheme.map { theme in
            NSColor(cgColor: theme.gutterBackground.cgColor)?.setFill()
            dirtyRect.fill()
            NSColor(cgColor: theme.gutterDivider.cgColor)?.setFill()
            NSRect(x: bounds.maxX - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()

            textView.flatMap { textView in textView.textLayoutManager.flatMap { manager in manager.textContentManager.map { (textView, manager, $0) } } }.map { textView, manager, content in
                let scrollOffsetY = textView.enclosingScrollView?.contentView.bounds.minY ?? 0
                let insetTop = textView.textContainerOrigin.y
                let visible = (scrollOffsetY - 40)...(scrollOffsetY + bounds.height + 40)
                let numberColor = NSColor(cgColor: theme[.lineNumber].cgColor) ?? .secondaryLabelColor
                let activeNumberColor = NSColor(cgColor: theme[.plain].cgColor) ?? .labelColor
                let currentHighlight = NSColor(cgColor: theme[.currentLine].cgColor)
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .right

                let start =
                    manager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, visible.lowerBound - insetTop)))?.rangeInElement.location ?? manager.textViewportLayoutController.viewportRange?.location
                start.map { start in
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
                            (line == activeLineIndex ? currentHighlight : nil).map { color in
                                color.setFill()
                                NSRect(x: 0, y: yInGutter, width: bounds.width - 1, height: frame.height).fill()
                            }
                            diffMarkers[line].flatMap { marker in NSColor(cgColor: theme[marker.highlight].cgColor) }.map { color in
                                color.setFill()
                                NSRect(x: bounds.width - 4, y: yInGutter + 1, width: 3, height: max(2, frame.height - 2)).fill()
                            }
                            let folded = folds.contains { fold in fold.lowerBound == lineIndex.lineRange(forLine: line).upperBound }
                            let label = "\(line + 1)\(folded ? " ▸" : "")" as NSString
                            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: line == activeLineIndex ? activeNumberColor : numberColor, .paragraphStyle: paragraph]
                            label.draw(in: NSRect(x: 4, y: yInGutter, width: bounds.width - 12, height: frame.height), withAttributes: attributes)

                            let focused = breakpoints?.wrappedValue.contains(line + 1) == true
                            (focused ? NSColor(cgColor: theme[.diagnosticError].cgColor) ?? .systemRed : nil).map { ink in
                                ink.setFill()
                                NSBezierPath(ovalIn: NSRect(x: 4, y: yInGutter + max(0, (frame.height - 6) / 2), width: 6, height: 6)).fill()
                            }
                            return true
                        }
                    }
                }
            }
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
                            let disclosure = gutterPoint.x >= bounds.maxX - 24
                            let fold = folds.filter({ fold in fold.lowerBound == end }).max(by: { first, next in first.upperBound < next.upperBound })
                            switch disclosure ? fold : nil {
                            case let fold?:
                                unfold?(fold);
                                return true
                            case nil: return toggleBreakpoint(atLine: line)
                            }
                        }
                    }
                }
            } ?? false
        (toggled ? nil : event).map { super.mouseDown(with: $0) }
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
