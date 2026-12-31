internal import Algorithms
internal import AppKit
public import Color
internal import ColorUI
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum CodeDiffMarker: Hashable, CaseIterable, Sendable {
    case addition
    case removal
    case modification

    public var token: ColorToken {
        switch self {
        case .addition: .addition
        case .removal: .removal
        case .modification: .modification
        }
    }

    var shape: CodeGutterMark.Shape {
        switch self {
        case .addition: .bar
        case .removal: .wedge
        case .modification: .dashes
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
            let edge = NSRect(x: line.minX, y: lane.minY + 1, width: size.width, height: max(2, lane.height - 2))
            color.setFill()
            switch self {
            case .bar: edge.fill()
            case .dashes: stride(from: edge.minY, to: edge.maxY, by: max(1, edge.width * 2)).forEach { y in NSRect(x: edge.minX, y: y, width: edge.width, height: min(edge.width, edge.maxY - y)).fill() }
            case .wedge:
                let (base, tip) = isRightToLeft ? (edge.minX, edge.maxX) : (edge.maxX, edge.minX)
                let path = NSBezierPath()
                path.move(to: CGPoint(x: base, y: edge.maxY - size.height))
                path.line(to: CGPoint(x: tip, y: edge.maxY - size.height / 2))
                path.line(to: CGPoint(x: base, y: edge.maxY))
                path.close()
                path.fill()
            case .dot: NSBezierPath(ovalIn: line).fill()
            case .symbol(let name):
                NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color]))?.draw(in: line)
            case .text(let text): (text as NSString).draw(at: line.origin, withAttributes: [.font: font, .foregroundColor: color])
            }
        }
    }

    @Init(label: "_") public var shape: Shape
    public var role: SolvedColorScheme.Role = .accent
    public var label: LocalizedStringResource? = nil
    public var action: (@MainActor @Sendable () -> Void)? = nil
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
        let lanes: [Lane]
        let starts: [CGFloat]
        let widths: [CGFloat]
        let gap: CGFloat
        let width: CGFloat

        init(_ measured: [(lane: Lane, width: CGFloat)], padding: CGFloat, minimumWidth: CGFloat) {
            let content = measured.reduce(0) { sum, entry in sum + entry.width }
            let (space, gap) = (max(0, minimumWidth - content - padding), padding / CGFloat(measured.count + 1))
            lanes = measured.map(\.lane)
            widths = measured.map { entry in entry.width + (entry.lane == .number ? space : 0) }
            starts = widths.reductions(gap) { start, width in start + width + gap }
            self.gap = gap
            width = content + padding + space
        }

        func frame(of lane: Lane, in row: NSRect, isRightToLeft: Bool) -> NSRect? {
            lanes.firstIndex(of: lane).map { index in
                NSRect(x: isRightToLeft ? row.maxX - starts[index] - widths[index] : row.minX + starts[index], y: row.minY, width: widths[index], height: row.height)
            }
        }

        func lane(at offset: CGFloat) -> Lane? { zip(lanes, starts.dropFirst()).first { _, next in offset < next - gap / 2 }?.0 ?? lanes.last }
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

    private var lines: CodeLineIndex { rendering.contents.lines }
    private var font: NSFont { rendering.style.numbers }
    private var metrics: EditorMetrics { rendering.look?.metrics ?? .standard }
    private var isRightToLeft: Bool { rendering.look?.isRightToLeft == true }
    private var isEnabled: Bool { host?.isEnabled == true }
    var breakpoints: Set<Int> { host?.behavior.breakpoints?.wrappedValue ?? [] }
    var diffMarkers: [Int: CodeDiffMarker] { host?.behavior.diffMarkers ?? [:] }

    func marks(on line: Int) -> [CodeGutterMark] { host?.behavior.gutter?(line + 1) ?? [] }

    override var isFlipped: Bool { true }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        removeAllToolTips()
        unsafe addToolTip(bounds, owner: self, userData: nil)
    }

    override var fittingSize: NSSize { NSSize(width: laneLayout.width, height: NSView.noIntrinsicMetric) }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? { [] }

    // --- [LAYOUT]

    private var laneLayout: Layout {
        let digits = String(repeating: "8", count: max(2, String(lines.lineCount).count)) as NSString
        let leading: [(lane: Lane, width: CGFloat?)] = [
            (.breakpoint, host?.behavior.breakpoints == nil ? nil : metrics.gutterBreakpointDiameter), (.diagnostic, rendering.contents.problems.ordered.isEmpty ? nil : metrics.gutterDiagnosticSize)
        ]
        let marked: [(lane: Lane, width: CGFloat?)] = markWidths.enumerated().map { index, width in (.mark(index), width) }
        let trailing: [(lane: Lane, width: CGFloat?)] = [
            (.number, digits.size(withAttributes: [.font: font]).width.rounded(.up)), (.disclosure, disclosure.size(withAttributes: [.font: font]).width.rounded(.up)),
            (.change, diffMarkers.isEmpty ? nil : metrics.gutterDiffMarkerWidth * 2)
        ]
        let shown = [leading, marked, trailing].joined().compactMap { entry in entry.width.map { width in (lane: entry.lane, width: width) } }
        return Layout(shown, padding: metrics.gutterHorizontalPadding, minimumWidth: metrics.gutterMinimumWidth)
    }

    private var disclosure: NSString { isRightToLeft ? "◂" : "▸" }

    func measureMarks() {
        let shown = host?.behavior.gutter == nil ? [] : rows(in: bounds)
        markWidths = shown.map { row in marks(on: row.line).map { mark in mark.shape.size(font: font, metrics: metrics).width.rounded(.up) } }.reduce(shown.isEmpty ? [] : markWidths) { widest, widths in
            (0..<max(widest.count, widths.count)).map { index in max(index < widest.count ? widest[index] : 0, index < widths.count ? widths[index] : 0) }
        }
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
            NSRect(x: isRightToLeft ? bounds.minX : bounds.maxX - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()
            let layout = laneLayout
            rows(in: dirtyRect).forEach { row in draw(row, in: layout, palette: palette) }
        }
    }

    private func draw(_ row: (line: Int, frame: NSRect, lineHeight: CGFloat), in layout: Layout, palette: ResolvedPalette) {
        let isActive = row.line == activeLine
        palette[.currentLine].nsColor.setFill()
        (isActive && highlightsActiveLine ? row.frame.insetBy(dx: 1, dy: 0) : .zero).fill()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = isRightToLeft ? .left : .right
        paragraph.lineBreakMode = .byClipping
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: palette[isActive ? SyntaxRole.plain : .lineNumber].nsColor, .paragraphStyle: paragraph]
        let labels: [(text: NSString, lane: Lane)?] = [("\(row.line + 1)" as NSString, .number), fold(on: row.line) == nil ? nil : (disclosure, .disclosure)]
        let own: [(shape: CodeGutterMark.Shape, lane: Lane, color: PerceptualColor)?] = [
            rendering.contents.problems.severity(on: row.line, in: lines).map { severity in (.symbol(severity.symbolName), .diagnostic, severity.color(in: palette)) },
            breakpoints.contains(row.line + 1) ? (.dot, .breakpoint, palette[.diagnosticError]) : nil, diffMarkers[row.line + 1].map { marker in (marker.shape, .change, palette[marker.token]) }
        ]
        let supplied = marks(on: row.line).enumerated().map { index, mark in (shape: mark.shape, lane: Lane.mark(index), color: palette[mark.role]) }
        func frame(of lane: Lane) -> NSRect? { layout.frame(of: lane, in: row.frame, isRightToLeft: isRightToLeft) }

        labels.compactMap(\.self).forEach { label in frame(of: label.lane).map { frame in label.text.draw(in: frame, withAttributes: attributes) } }
        (own.compactMap(\.self) + supplied).forEach { entry in
            frame(of: entry.lane).map { frame in entry.shape.draw(in: frame, lineHeight: row.lineHeight, color: entry.color.nsColor, font: font, metrics: metrics, isRightToLeft: isRightToLeft) }
        }
    }

    // --- [INPUT]

    private func hit(at point: NSPoint) -> (line: Int, lane: Lane)? {
        let row = rows(in: NSRect(x: bounds.minX, y: point.y, width: bounds.width, height: 1)).last { row in row.frame.minY <= point.y }
        return row.flatMap { row in laneLayout.lane(at: isRightToLeft ? bounds.maxX - point.x : point.x - bounds.minX).map { lane in (row.line, lane) } }
    }

    func view(_: NSView, stringForToolTip _: NSView.ToolTipTag, point: NSPoint, userData _: UnsafeMutableRawPointer?) -> String {
        hit(at: point).map { line, lane in
            let range = lines.lineRange(forLine: line)
            let labels = marks(on: line).enumerated().compactMap { index, mark in mark.label.map { label in (lane: Lane.mark(index), text: label.resolved(in: host?.locale ?? .current)) } }
            let own = labels.filter { label in label.lane == lane }.map(\.text)
            return (own.isEmpty ? rendering.contents.problems.overlapping(range.lowerBound..<range.upperBound).map(\.message) + labels.map(\.text) : own).joined(separator: "\n")
        } ?? ""
    }

    func actions(on line: Int) -> [(title: LocalizedStringResource, act: @MainActor () -> Void)] {
        let named = marks(on: line).enumerated().map { index, mark in (title: mark.label, lane: Lane.mark(index)) }
        let offered: [(title: LocalizedStringResource?, lane: Lane)] = [(.toggleBreakpoint, .breakpoint)] + named
        return offered.compactMap { title, lane in title.flatMap { title in action(on: line, in: lane).map { act in (title, act) } } }
    }

    private func fold(on line: Int) -> Range<Int>? { rendering.contents.folds.longest(from: lines.lineRange(forLine: line).upperBound) }

    private func action(on line: Int, in lane: Lane) -> (@MainActor () -> Void)? {
        let toggle: @MainActor () -> Void = { [weak self] in
            self?.host?.behavior.breakpoints?.wrappedValue.formSymmetricDifference([line + 1])
            self?.needsDisplay = true
        }
        return switch lane {
        case .disclosure: fold(on: line).map { [host] fold -> @MainActor () -> Void in { host?.session.unfold(fold) } }
        case .mark(let index): isEnabled ? marks(on: line).dropFirst(index).first?.action : nil
        case .breakpoint, .diagnostic, .number: isEnabled && host?.behavior.breakpoints != nil ? toggle : nil
        case .change: nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        let handled = hit(at: convert(event.locationInWindow, from: nil)).flatMap { line, lane in action(on: line, in: lane) }
        let forward: @MainActor () -> Void = { super.mouseDown(with: event) }
        (handled ?? forward)()
    }
}

private struct BoundSession<Content: View>: View {
    private struct Exchange: Equatable {
        let version: EditorDocumentVersion?
        let proposed: EditorDocumentVersion?
        let text: String

        static func == (lhs: Self, rhs: Self) -> Bool { (lhs.version, lhs.proposed) == (rhs.version, rhs.proposed) && lhs.text.hasSameBytes(as: rhs.text) }
    }

    @Binding var text: String
    let content: (EditorSession) -> Content

    @State private var bound: (session: EditorSession, text: String, proposed: EditorDocumentVersion?)?

    var body: some View {
        ZStack { bound.map { bound in content(bound.session) } }.onChange(
            of: Exchange(version: bound?.session.document.version, proposed: bound?.proposed, text: text), initial: true, exchange)
    }

    private func exchange() {
        let session = bound?.session ?? EditorSession(document: EditorDocument(text))
        let (document, known) = (session.document, bound?.text ?? text)
        let isImported = bound?.proposed == document.version || bound?.proposed == nil && !text.hasSameBytes(as: known)
        document.replace(with: isImported ? text : document.text)
        let proposal = isImported || document.text.hasSameBytes(as: known) ? nil : document.text
        bound = (session, isImported ? text : known, proposal.map { _ in document.version })
        proposal.map { proposal in text = proposal }
    }
}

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
