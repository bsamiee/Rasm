internal import Algorithms
internal import AppKit
public import Color
internal import ColorUI
private import Combine
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CodeEditor: View {
    private enum Source {
        case session(EditorSession)
        case text(Binding<String>)
    }

    private let title: LocalizedStringResource
    private let source: Source
    private let highlight: CodeHighlighter?
    private let configuration: CodeEditorConfiguration
    private let prompt: LocalizedStringResource?

    public init(
        _ title: LocalizedStringResource, session: EditorSession, highlight: CodeHighlighter? = nil, configuration: CodeEditorConfiguration = CodeEditorConfiguration(),
        prompt: LocalizedStringResource? = nil
    ) { (self.title, source, self.highlight, self.configuration, self.prompt) = (title, .session(session), highlight, configuration, prompt) }

    public init(
        _ title: LocalizedStringResource, text: Binding<String>, highlight: CodeHighlighter? = nil, configuration: CodeEditorConfiguration = CodeEditorConfiguration(),
        prompt: LocalizedStringResource? = nil
    ) { (self.title, source, self.highlight, self.configuration, self.prompt) = (title, .text(text), highlight, configuration, prompt) }

    public var body: some View {
        switch source {
        case .session(let session): editor(session)
        case .text(let text): BoundSession(text: text, content: editor)
        }
    }

    private func editor(_ session: EditorSession) -> some View {
        EditorView(title: title, session: session, mode: .code(highlight), configuration: configuration, prompt: prompt).accessibilityTextContentType(.sourceCode).windowFocusScope()
    }
}

public struct CodeEditorConfiguration: Equatable, Hashable, Sendable {
    public var showsLineNumbers: Bool
    public var wrapsLines: Bool
    public var highlightsCurrentLine: Bool
    public var isEditable: Bool
    public var tabWidth: Int { didSet { tabWidth = max(1, tabWidth) } }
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

public enum CodeDiffMarker: Hashable, CaseIterable, Sendable {
    case addition
    case removal
    case modification

    public var token: ColorToken { mark.token }

    var mark: (token: ColorToken, shape: CodeGutterMark.Shape, label: LocalizedStringResource) {
        switch self {
        case .addition: (.addition, .bar, .added)
        case .removal: (.removal, .wedge, .removed)
        case .modification: (.modification, .dashes, .changed)
        }
    }
}

@MemberwiseInit(.public) public struct CodeGutterMark: Sendable {
    public enum Shape: Hashable, Sendable {
        case bar
        case dashes
        case wedge
        case dot
        case symbol(String)
        case text(String)

        @MainActor func size(font: NSFont, metrics: EditorMetrics) -> CGSize {
            let edge = metrics.gutterDiffMarkerWidth
            return switch self {
            case .bar, .dashes: CGSize(width: edge, height: 0)
            case .wedge: CGSize(width: edge * 2, height: edge * 2)
            case .dot: CGSize(width: metrics.gutterBreakpointDiameter, height: metrics.gutterBreakpointDiameter)
            case .symbol: CGSize(width: metrics.gutterDiagnosticSize, height: metrics.gutterDiagnosticSize)
            case .text(let text): (text as NSString).size(withAttributes: [.font: font])
            }
        }

        @MainActor func draw(in lane: NSRect, lineHeight: CGFloat, color: NSColor, font: NSFont, metrics: EditorMetrics, isRightToLeft: Bool) {
            let size = size(font: font, metrics: metrics)
            let line = NSRect(x: isRightToLeft ? lane.maxX - size.width : lane.minX, y: lane.minY + max(0, (lineHeight - size.height) / 2), width: size.width, height: size.height)
            let inset = min(metrics.gutterDiffMarkerWidth, lane.height) / 2
            let edge = NSRect(x: line.minX, y: lane.minY + inset, width: size.width, height: max(0, lane.height - 2 * inset))
            color.setFill()
            switch self {
            case .bar: edge.fill()
            case .dashes:
                stride(from: edge.minY, to: edge.maxY, by: max(1, edge.width * 2)).forEach { y in NSRect(x: edge.minX, y: y, width: edge.width, height: min(edge.width, edge.maxY - y)).fill() }
            case .wedge:
                let (base, tip) = isRightToLeft ? (edge.minX, edge.maxX) : (edge.maxX, edge.minX)
                let path = NSBezierPath()
                path.move(to: CGPoint(x: base, y: edge.maxY - size.height))
                path.line(to: CGPoint(x: tip, y: edge.maxY - size.height / 2))
                path.line(to: CGPoint(x: base, y: edge.maxY))
                path.close()
                path.fill()
            case .dot: NSBezierPath(ovalIn: line).fill()
            case .symbol(let name): NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color]))?.draw(in: line)
            case .text(let text): (text as NSString).draw(in: line.intersection(lane), withAttributes: [.font: font, .foregroundColor: color])
            }
        }
    }

    @Init(label: "_") public var shape: Shape
    public var role: SolvedColorScheme.Role = .accent
    public var label: LocalizedStringResource? = nil
    public var action: (@MainActor @Sendable () -> Void)? = nil
}

final class CodeLineGutterView: NSView, NSViewToolTipOwner {
    enum Lane: Hashable {
        case breakpoint
        case diagnostic
        case mark(Int)
        case number
        case disclosure
        case change
    }

    private struct Layout {
        let lanes: [(lane: Lane, start: CGFloat, width: CGFloat)]
        let gap: CGFloat
        let width: CGFloat

        init(_ measured: [(lane: Lane, width: CGFloat)], padding: CGFloat, minimumWidth: CGFloat) {
            let content = measured.reduce(padding) { sum, entry in sum + entry.width }
            let (extra, gap) = (max(0, minimumWidth - content), padding / CGFloat(measured.count + 1))
            let widths = measured.map { entry in entry.width + (entry.lane == .number ? extra : 0) }
            let starts = widths.reductions(gap) { start, width in start + width + gap }
            (width, self.gap) = (content + extra, gap)
            lanes = zip(measured, zip(starts, widths)).map { entry, slot in (entry.lane, slot.0, slot.1) }
        }

        func frame(of lane: Lane, in row: NSRect, isRightToLeft: Bool) -> NSRect? {
            lanes.first { entry in entry.lane == lane }.map { entry in
                NSRect(x: isRightToLeft ? row.maxX - entry.start - entry.width : row.minX + entry.start, y: row.minY, width: entry.width, height: row.height)
            }
        }

        func lane(at offset: CGFloat) -> Lane? { lanes.first { entry in offset < entry.start + entry.width + gap / 2 }?.lane ?? lanes.last?.lane }
    }

    private let rendering: EditorRendering
    var host: EditorHost?
    @Invalidating(.display) var activeLine: Int? = nil
    @Invalidating(.display) var highlightsActiveLine = false
    @Invalidating(.display) private var markWidths: [CGFloat] = []

    init(_ rendering: EditorRendering) {
        self.rendering = rendering
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        setAccessibilityElement(false)
    }

    required init?(coder _: NSCoder) { nil }

    var breakpoints: Set<Int> { host?.behavior.breakpoints?.wrappedValue ?? [] }
    var diffMarkers: [Int: CodeDiffMarker] { host?.behavior.diffMarkers ?? [:] }
    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { NSSize(width: laneLayout.width, height: NSView.noIntrinsicMetric) }

    private var lines: CodeLineIndex { rendering.contents.lines }
    private var font: NSFont { rendering.style.numbers }
    private var metrics: EditorMetrics { rendering.look?.metrics ?? .standard }
    private var isRightToLeft: Bool { rendering.look?.isRightToLeft == true }
    private var isEnabled: Bool { host?.isEnabled == true }
    private var hairline: CGFloat { host?.hairline ?? convertFromBacking(CGSize(width: 1, height: 1)).width }

    private func marks(on line: Int) -> [CodeGutterMark] { host?.behavior.gutter?(line + 1) ?? [] }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        removeAllToolTips()
        unsafe addToolTip(bounds, owner: self, userData: nil)
    }

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }

    private func fold(on line: Int) -> Range<Int>? { rendering.contents.folds.longest(from: lines.lineRange(forLine: line).upperBound) }

    // --- [LAYOUT]

    private var laneLayout: Layout {
        let digits = String(lines.lineCount) as NSString
        let diagnostics = rendering.contents.problems.ordered.isEmpty ? nil : metrics.diagnosticMarks.values.map { shape in shape.size(font: font, metrics: metrics).width }.max()
        let leading: [(lane: Lane, width: CGFloat?)] = [(.breakpoint, host?.behavior.breakpoints == nil ? nil : metrics.gutterBreakpointDiameter), (.diagnostic, diagnostics)]
        let marked: [(lane: Lane, width: CGFloat?)] = markWidths.enumerated().map { index, width in (.mark(index), width) }
        let trailing: [(lane: Lane, width: CGFloat?)] = [
            (.number, digits.size(withAttributes: [.font: font]).width.rounded(.up)), (.disclosure, disclosure?.size(font: font, metrics: metrics).width),
            (.change, diffMarkers.isEmpty ? nil : metrics.gutterDiffMarkerWidth * 2)
        ]
        let shown = [leading, marked, trailing].joined().compactMap { entry in entry.width.map { width in (lane: entry.lane, width: width) } }
        return Layout(shown, padding: metrics.gutterHorizontalPadding, minimumWidth: metrics.gutterMinimumWidth)
    }

    private var disclosure: CodeGutterMark.Shape? { host.map { host in .symbol(host.behavior.foldSymbol) } }

    func measureMarks() {
        let shown = host?.behavior.gutter == nil ? [] : rows(in: bounds)
        let widths = shown.lazy.flatMap { [self, font, metrics] row in
            marks(on: row.line).enumerated().lazy.map { index, mark in (index, mark.shape.size(font: font, metrics: metrics).width.rounded(.up)) }
        }
        markWidths = Dictionary(widths, uniquingKeysWith: max).sorted { left, right in left.key < right.key }.map(\.value)
    }

    private func rows(in rect: NSRect) -> [(line: Int, frame: NSRect, lineHeight: CGFloat)] {
        rendering.textView.flatMap { view in
            view.textLayoutManager.map { manager in
                let top = convert(CGPoint(x: 0, y: view.textContainerOrigin.y), from: view).y
                return manager.fragments(in: (rect.minY - top)...(rect.maxY - top)).map { fragment in
                    let frame = NSRect(x: bounds.minX, y: fragment.layoutFragmentFrame.minY + top, width: bounds.width, height: fragment.layoutFragmentFrame.height)
                    let line = lines.lineIndex(atUTF16Offset: manager.offset(of: fragment.rangeInElement.location))
                    return (line, frame, fragment.textLineFragments.first?.typographicBounds.height ?? frame.height)
                }
            }
        } ?? []
    }

    // --- [DRAWING]

    override func draw(_ dirtyRect: NSRect) {
        (rendering.look?.appearance.resolved).map { palette in
            palette[.codeGutter].nsColor.setFill()
            dirtyRect.fill()
            palette[.borderSubtle].nsColor.setFill()
            NSRect(x: isRightToLeft ? bounds.minX : bounds.maxX - hairline, y: dirtyRect.minY, width: hairline, height: dirtyRect.height).fill()
            let layout = laneLayout
            rows(in: dirtyRect).forEach { row in draw(row, in: layout, palette: palette) }
        }
    }

    private func draw(_ row: (line: Int, frame: NSRect, lineHeight: CGFloat), in layout: Layout, palette: ResolvedPalette) {
        let isActive = row.line == activeLine
        palette[.currentLine].nsColor.setFill()
        (isActive && highlightsActiveLine ? row.frame.insetBy(dx: hairline, dy: 0) : .zero).fill()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = isRightToLeft ? .left : .right
        paragraph.lineBreakMode = .byClipping
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: palette[isActive ? SyntaxRole.plain : .lineNumber].nsColor, .paragraphStyle: paragraph]
        let own: [(shape: CodeGutterMark.Shape, lane: Lane, color: PerceptualColor)?] = [
            fold(on: row.line).flatMap { _ in disclosure.map { shape in (shape, .disclosure, palette[SyntaxRole.lineNumber]) } },
            rendering.contents.problems.severity[row.line].flatMap { severity in metrics.diagnosticMarks[severity].map { shape in (shape, .diagnostic, palette[severity.token]) } },
            breakpoints.contains(row.line + 1) ? (.dot, .breakpoint, palette[.diagnosticError]) : nil, (diffMarkers[row.line + 1]?.mark).map { mark in (mark.shape, .change, palette[mark.token]) }
        ]
        let supplied = marks(on: row.line).enumerated().map { index, mark in (shape: mark.shape, lane: Lane.mark(index), color: palette[mark.role]) }
        func frame(of lane: Lane) -> NSRect? { layout.frame(of: lane, in: row.frame, isRightToLeft: isRightToLeft) }

        frame(of: .number).map { frame in ("\(row.line + 1)" as NSString).draw(in: frame, withAttributes: attributes) }
        (own.compactMap(\.self) + supplied).forEach { entry in
            frame(of: entry.lane).map { frame in entry.shape.draw(in: frame, lineHeight: row.lineHeight, color: entry.color.nsColor, font: font, metrics: metrics, isRightToLeft: isRightToLeft) }
        }
    }

    // --- [INPUT]

    func view(_: NSView, stringForToolTip _: NSView.ToolTipTag, point: NSPoint, userData _: UnsafeMutableRawPointer?) -> String {
        hit(at: point).map { line, lane in
            let range = lines.lineRange(forLine: line)
            let labels = marks(on: line).enumerated().compactMap { index, mark in mark.label.map { label in (lane: Lane.mark(index), text: label.resolved(in: host?.locale ?? .current)) } }
            let own = labels.filter { label in label.lane == lane }.map(\.text)
            let problems = rendering.contents.problems.overlapping(range.lowerBound..<range.upperBound, includesEnd: line == lines.lineCount - 1)
            return (own.isEmpty ? problems.map(\.message) + labels.map(\.text) : own).joined(separator: "\n")
        } ?? ""
    }

    func actions(on line: Int) -> [(title: LocalizedStringResource, act: @MainActor () -> Void)] {
        let toggle = action(on: line, in: .breakpoint).map { act in [(LocalizedStringResource.toggleBreakpoint, act)] } ?? []
        return isEnabled ? toggle + marks(on: line).compactMap { mark in mark.label.flatMap { label in mark.action.map { act in (label, act) } } } : []
    }

    override func mouseDown(with event: NSEvent) {
        let handled = hit(at: convert(event.locationInWindow, from: nil)).flatMap { line, lane in action(on: line, in: lane) }
        let forward: @MainActor () -> Void = { super.mouseDown(with: event) }
        (handled ?? forward)()
    }

    private func hit(at point: NSPoint) -> (line: Int, lane: Lane)? {
        let row = rows(in: NSRect(x: bounds.minX, y: point.y, width: bounds.width, height: 1)).last { row in row.frame.minY <= point.y }
        return row.flatMap { row in laneLayout.lane(at: isRightToLeft ? bounds.maxX - point.x : point.x - bounds.minX).map { lane in (row.line, lane) } }
    }

    private func action(on line: Int, in lane: Lane) -> (@MainActor () -> Void)? {
        let toggle: @MainActor () -> Void = { [weak self] in
            self?.host?.behavior.breakpoints?.wrappedValue.formSymmetricDifference([line + 1])
            self?.needsDisplay = true
        }
        return switch lane {
        case .disclosure: isEnabled ? fold(on: line).map { [host] fold -> @MainActor () -> Void in { host?.session.unfold(fold) } } : nil
        case .mark(let index): isEnabled ? marks(on: line).dropFirst(index).first?.action : nil
        case .breakpoint, .diagnostic, .number: isEnabled && host?.behavior.breakpoints != nil ? toggle : nil
        case .change: nil
        }
    }
}

private struct BoundSession<Content: View>: View {
    @MainActor private final class Source: Combine.ObservableObject {
        let session: EditorSession
        var known: String

        init(_ text: String) {
            session = EditorSession(document: EditorDocument(text))
            known = text
        }
    }

    private struct Exchange: Equatable {
        let version: EditorDocumentVersion
        let proposed: EditorDocumentVersion?
        let text: String

        static func == (lhs: Self, rhs: Self) -> Bool { (lhs.version, lhs.proposed) == (rhs.version, rhs.proposed) && lhs.text.hasSameBytes(as: rhs.text) }
    }

    @Binding var text: String

    let content: (EditorSession) -> Content

    @StateObject private var source: Source
    @State private var proposed: EditorDocumentVersion?

    init(text: Binding<String>, content: @escaping (EditorSession) -> Content) {
        _text = text
        _source = StateObject(wrappedValue: Source(text.wrappedValue))
        self.content = content
    }

    var body: some View { content(source.session).onChange(of: Exchange(version: source.session.document.version, proposed: proposed, text: text), initial: true, exchange) }

    private func exchange() {
        let document = source.session.document
        let accepted = text
        let outgoing = proposed != document.version && accepted.hasSameBytes(as: source.known) && !document.text.hasSameBytes(as: source.known) ? document.version : nil
        (source.known, proposed) = (accepted, outgoing)
        switch outgoing {
        case .some: text = document.text
        case nil: document.replace(with: accepted)
        }
    }
}
