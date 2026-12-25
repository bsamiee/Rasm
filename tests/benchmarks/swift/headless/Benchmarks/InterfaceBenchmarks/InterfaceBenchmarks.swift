internal import AppKit
internal import BenchmarkSupport
internal import Interface
internal import SwiftUI

// --- [INPUTS] --------------------------------------------------------------------------

private let cell: CGFloat = 48
private let tags = (0..<1_000).map { (index: Int) -> (id: Int, width: CGFloat) in (index, CGFloat(24 + index * 37 % 71)) }

private func scattered(_ count: Int) -> [(id: Int, bounds: CGRect)] {
    let columns = Int(Double(count).squareRoot().rounded(.up))
    return (0..<count).map { (index: Int) -> (id: Int, bounds: CGRect) in
        let (row, column) = index.quotientAndRemainder(dividingBy: columns)
        let across = CGFloat(column) + CGFloat(index * 37 % 11) / 22
        let down = CGFloat(row) + CGFloat(index * 53 % 13) / 26
        return (index, CGRect(x: cell * across, y: cell * down, width: CGFloat(12 + index * 29 % 17), height: CGFloat(10 + index * 31 % 19)))
    }
}

private func distance(_ point: CGPoint, _ bounds: CGRect) -> CGFloat {
    let dx: CGFloat = max(bounds.minX - point.x, 0, point.x - bounds.maxX)
    let dy: CGFloat = max(bounds.minY - point.y, 0, point.y - bounds.maxY)
    return (dx * dx + dy * dy).squareRoot()
}

private func filledHeight(_ width: CGFloat) -> CGFloat {
    let filled = tags.reduce(into: (lines: 1, used: CGFloat.zero)) { row, tag in
        let used: CGFloat = row.used + tag.width
        row = used <= width ? (row.lines, used) : (row.lines + 1, tag.width)
    }
    return 20 * CGFloat(filled.lines)
}

private func source(_ bytes: Int) -> String {
    let line = "    let total = values.reduce(0) { sum, value in sum + value }\n"
    return String(repeating: line, count: bytes / line.utf8.count)
}

private struct Lookup: Sendable {
    let items: [(id: Int, bounds: CGRect)]
    let index: SpatialIndex<Int>
    let points: [CGPoint]

    init(rectangles count: Int) {
        let extent = cell * CGFloat(count).squareRoot()
        items = scattered(count)
        index = SpatialIndex(items)
        points = (1...64).map { (step: Int) -> CGPoint in
            let turn = CGFloat(step) * 0.618_033_988_75
            let across = turn.truncatingRemainder(dividingBy: 1)
            let down = (turn * 1.7).truncatingRemainder(dividingBy: 1)
            return CGPoint(x: extent * across, y: extent * down)
        }
    }

    var nearest: [CGFloat] { points.map { point in index.nearest(to: point)?.distance ?? .infinity } }

    var nearestByScan: [CGFloat] { points.map { point in items.map { item in distance(point, item.bounds) }.min() ?? .nan } }
}

// --- [VIEWS] ---------------------------------------------------------------------------

@MainActor private final class Observed {
    var height: CGFloat = 0
    var lit: Set<Int> = []
}

private struct Tags: View {
    let observed: Observed
    var width: CGFloat = 900

    var body: some View {
        FlowLayout(spacing: 0, lineSpacing: 0) { ForEach(tags, id: \.id) { tag in Color.clear.frame(width: tag.width, height: 20) } }.frame(width: width).onGeometryChange(for: CGFloat.self) {
            geometry in
            geometry.size.height
        } action: { height in
            observed.height = height
        }
    }
}

private struct Commands: View {
    struct Command: Identifiable { let id: Int }

    let observed: Observed
    let outline = Outline((0..<10_000).map(Command.init))
    var highlighted: Int?

    var body: some View { ListBox(outline, highlighted: .constant(highlighted), activate: { _ in }, row: label) }

    private func label(_ command: Command, _ isHighlighted: Bool) -> Text {
        observed.lit.formUnion(isHighlighted ? [command.id] : [])
        return Text(verbatim: "Command \(command.id)")
    }
}

@MainActor private final class Window<Content: View> {
    private let host: NSHostingView<Content>
    private let window: NSWindow

    init(_ content: Content, width: CGFloat, height: CGFloat) {
        host = NSHostingView(rootView: content)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
    }

    var content: Content {
        get { host.rootView }
        set {
            host.rootView = newValue
            host.layoutSubtreeIfNeeded()
        }
    }

    var textView: NSTextView? { Self.textView(in: host) }

    private static func textView(in view: NSView) -> NSTextView? { view as? NSTextView ?? view.subviews.lazy.compactMap(textView).first }
}

@MainActor private final class Editing {
    let source: String
    private let session: EditorSession
    private let window: Window<CodeEditor>
    private let view: NSTextView

    init(_ source: String) throws(CocoaError) {
        self.source = source
        session = EditorSession(document: EditorDocument(.source(source)))
        window = Window(CodeEditor("Source", session: session), width: 800, height: 600)
        view =
            switch window.textView {
            case let view?: view
            case nil: throw CocoaError(.featureUnsupported)
            }
    }

    var text: String { session.document.content.string }

    func isRestored(after lengths: [Int]) -> Bool {
        let length = source.utf16.count
        return lengths == [length + 1, length] && text == source
    }

    func typeAndDelete() -> [Int] {
        let middle = source.utf16.count / 2
        return [("x", 0), ("", 1)].map { (typed: String, replaced: Int) -> Int in
            view.insertText(typed, replacementRange: NSRange(location: middle, length: replaced))
            return text.utf16.count
        }
    }
}

extension Window<Tags> {
    func heights(at widths: [CGFloat]) -> [CGFloat] {
        widths.map { width in
            content.width = width
            return content.observed.height
        }
    }
}

extension Window<Commands> {
    func lit(at rows: [Int]) -> [Int] {
        rows.flatMap { row in
            content.observed.lit = []
            content.highlighted = row
            return content.observed.lit.sorted()
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    [100, 100_000].forEach { count in
        BenchmarkCase("find-nearest", "scattered", count, "rectangles", moves: [.instructions, .timed], input: Lookup.init(rectangles:), run: \.nearest) { lookup, found in
            let errors = zip(found, lookup.nearestByScan).map { (nearest: CGFloat, wanted: CGFloat) -> CGFloat in abs(nearest - wanted) }
            return errors.count == lookup.points.count && errors.allSatisfy { error in error < 1e-9 }
        }.register()
    }
    BenchmarkCase("flow-tags", "resized", tags.count, "tags", moves: [.instructions, .timed]) { _ in
        await MainActor.run { Window(Tags(observed: Observed()), width: 1_000, height: 4_000) }
    } run: { window in
        await MainActor.run { window.heights(at: [600, 900]) }
    } check: { _, heights in
        heights == [filledHeight(600), filledHeight(900)]
    }.register()
    BenchmarkCase("step-list", "arrow", 10_000, "rows", moves: [.instructions, .timed]) { _ in
        await MainActor.run { Window(Commands(observed: Observed()), width: 320, height: 480) }
    } run: { window in
        await MainActor.run { window.lit(at: [1, 2]) }
    } check: { _, lit in
        lit == [1, 2]
    }.register()
    [100_000, 10_000_000].forEach { bytes in
        BenchmarkCase("type-character", "middle", bytes, "bytes", moves: [.counted, .timed]) { bytes in
            try await MainActor.run { try Editing(source(bytes)) }
        } run: { editing in
            await MainActor.run { editing.typeAndDelete() }
        } check: { editing, lengths in
            await MainActor.run { editing.isRestored(after: lengths) }
        }.register()
    }
}
