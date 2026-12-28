internal import AppKit
internal import BenchmarkSupport
internal import Canvas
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
    let filled = tags.reduce((lines: 1, used: CGFloat.zero)) { row, tag in
        let used: CGFloat = row.used + tag.width
        return used <= width ? (row.lines, used) : (row.lines + 1, tag.width)
    }
    return 20 * CGFloat(filled.lines)
}

private func source(_ bytes: Int) -> String {
    let line = "    let total = values.reduce(0) { sum, value in sum + value }\n"
    let (lines, padding) = bytes.quotientAndRemainder(dividingBy: line.utf8.count)
    return String(repeating: line, count: lines) + String(repeating: " ", count: padding)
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

    var nearestByScan: [CGFloat] { points.map { point in items.lazy.map { item in distance(point, item.bounds) }.min() ?? .nan } }
}

private func moved(_ origins: [CGPoint]) -> CGSize? { origins.count == 2 ? CGSize(width: origins[0].x - origins[1].x, height: origins[0].y - origins[1].y) : nil }

private func chain(_ count: Int) -> GraphModel<Int, Int, Int, Int> {
    let columns = Int(Double(count).squareRoot().rounded(.up))
    let nodes = (0..<count).map { (index: Int) -> GraphNodeSpec<Int, Int, Int> in
        let (row, column) = index.quotientAndRemainder(dividingBy: columns)
        let frame = CGRect(x: 200 * column, y: 120 * row, width: 120, height: 60)
        return GraphNodeSpec(
            id: index, frame: frame, ports: [GraphPort(id: 2 * index, edge: .leading, kind: 0, direction: .input), GraphPort(id: 2 * index + 1, edge: .trailing, kind: 0, direction: .output)])
    }
    let edges = (1..<count).map { (index: Int) -> GraphEdgeSpec<Int, Int, Int> in
        GraphEdgeSpec(id: index, sourceNodeID: index - 1, sourcePortID: 2 * index - 1, targetNodeID: index, targetPortID: 2 * index)
    }
    return GraphModel(nodes: nodes, edges: edges)
}

// --- [VIEWS] ---------------------------------------------------------------------------

@MainActor private final class Observed {
    var height: CGFloat = 0
    var lit: Set<Int> = []
    var origins: [Int: CGPoint] = [:]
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
    let outline: Outline<Command>
    var highlighted: Int?

    var body: some View { ListBox(outline, highlighted: .constant(highlighted), activate: { _ in }, row: label) }

    private func label(_ command: Command, _ isHighlighted: Bool) -> Text {
        observed.lit.formUnion(isHighlighted ? [command.id] : [])
        return Text(verbatim: "Command \(command.id)")
    }
}

private struct Graph: View {
    let observed: Observed
    let model: GraphModel<Int, Int, Int, Int>
    let resting: CanvasViewport
    var panned: CGSize = .zero

    var body: some View {
        GraphCanvas(
            model: .constant(model), viewport: .constant(resting.translated(by: panned)), makeEdgeID: { source, _ in source }, nodeLabel: { node in Text(verbatim: "Node \(node.id)") },
            nodeContent: card)
    }

    private func card(_ node: GraphNodeSpec<Int, Int, Int>, _: GraphNodeState, _: Bool) -> some View {
        Color.clear.onGeometryChange(for: CGPoint.self) { geometry in
            geometry.frame(in: .global).origin
        } action: { origin in
            observed.origins[node.id] = origin
        }
    }
}

@MainActor private final class Window<Content: View> {
    private let host: NSHostingView<Content>
    private let window: NSWindow

    init(_ content: Content, width: CGFloat, height: CGFloat, in make: (CGRect) -> NSWindow = { frame in NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true) }) {
        host = NSHostingView(rootView: content)
        window = make(CGRect(x: 0, y: 0, width: width, height: height))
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

    func layOut() {
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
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
        session = EditorSession(document: EditorDocument(source))
        window = Window(CodeEditor("Source", session: session), width: 800, height: 600)
        view =
            switch window.textView {
            case let view?: view
            case nil: throw CocoaError(.featureUnsupported)
            }
    }

    var text: String { session.document.text }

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

private final class ShownPanel: NSPanel {
    override var isVisible: Bool { true }
    override var isKeyWindow: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

@MainActor private final class Notices {
    private let overlays = OverlayController()
    private let notice = Overlay(.toast) { $0.lane.waitingLimit = .max }
    private let window: Window<WindowRoot<Color>>

    init() async throws(CancellationError) {
        let events = overlays.events()
        window = Window(WindowRoot(overlays: overlays) { Color.clear }, width: 800, height: 600) { frame in
            ShownPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        }
        window.layOut()
        switch overlays.isAttached {
        case false where !(await events.contains(.attached)): throw CancellationError()
        default: ()
        }
    }

    func show(_ count: Int) -> [Int] {
        let shown = (0..<count).map { (_: Int) -> Overlay.Presentation in overlays.present(notice, animated: false) { EmptyView() } }
        window.layOut()
        let live = shown.count { presentation in presentation.phase.isLive }
        overlays.dismiss(animated: false)
        window.layOut()
        return [live, shown.count { presentation in presentation.phase.endReason != nil }]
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

extension Window<Graph> {
    func origins(of node: Int, at pans: [CGSize]) -> [CGPoint] {
        pans.map { panned in
            content.observed.origins = [:]
            content.panned = panned
            return content.observed.origins[node] ?? .zero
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
        BenchmarkCase("find-nearest", "scattered", count, "rectangles", moves: [.instructions, .timed], input: { Lookup(rectangles: $0) }, run: \.nearest) { lookup, found in
            found.elementsEqual(lookup.nearestByScan) { nearest, wanted in abs(nearest - wanted) < 1e-9 }
        }.register()
    }
    BenchmarkCase("flow-tags", "resized", tags.count, "tags", moves: [.instructions, .timed]) { _ in
        await MainActor.run { Window(Tags(observed: Observed()), width: 1_000, height: 4_000) }
    } run: { window in
        await MainActor.run { window.heights(at: [600, 900]) }
    } check: { _, heights in
        heights == [filledHeight(600), filledHeight(900)]
    }.register()
    BenchmarkCase("step-list", "arrow", 10_000, "rows", moves: [.instructions, .timed]) { count in
        await MainActor.run { Window(Commands(observed: Observed(), outline: Outline((0..<count).map(Commands.Command.init))), width: 320, height: 480) }
    } run: { window in
        await MainActor.run { window.lit(at: [1, 2]) }
    } check: { _, lit in
        lit == [1, 2]
    }.register()
    [4, 256].forEach { count in
        BenchmarkCase("show-notices", "burst", count, "notices", moves: [.instructions, .timed]) { _ in
            try await Notices()
        } run: { notices in
            await notices.show(count)
        } check: { _, counts in
            counts == [Overlay.toast.lane.capacity, count]
        }.register()
    }
    [16, 1_024].forEach { nodes in
        BenchmarkCase("pan-graph", "chained", nodes, "nodes", moves: [.instructions, .timed]) { nodes in
            let resting = CanvasViewport(viewportSize: CGSize(width: 1_000, height: 700)) ?? CanvasViewport()
            return await MainActor.run { Window(Graph(observed: Observed(), model: chain(nodes), resting: resting), width: 1_000, height: 700) }
        } run: { window in
            await MainActor.run { window.origins(of: 0, at: [CGSize(width: 40, height: 24), .zero]) }
        } check: { _, origins in
            moved(origins) == CGSize(width: 40, height: 24)
        }.register()
    }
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
