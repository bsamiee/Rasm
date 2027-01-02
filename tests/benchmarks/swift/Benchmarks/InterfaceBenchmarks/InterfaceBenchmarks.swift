internal import AppKit
internal import BenchmarkSupport
internal import Canvas
internal import Color
internal import Interface
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [INPUTS]

private let rowHeight: CGFloat = 20
private let locale = Locale(identifier: "en_US_POSIX")
private let tags = (0..<1_000).map { (index: Int) -> (id: Int, width: CGFloat) in (index, CGFloat(24 + index * 37 % 71)) }

private struct Lookup: Sendable {
    let items: [(id: Int, bounds: CGRect)]
    let index: SpatialIndex<Int>
    let points: [CGPoint]

    init(rectangles count: Int) {
        let cell: CGFloat = 48
        let side = CGFloat(count).squareRoot()
        let extent = cell * side
        let columns = Int(side.rounded(.up))
        items = (0..<count).map { index in
            let (row, column) = index.quotientAndRemainder(dividingBy: columns)
            let across = CGFloat(column) + CGFloat(index * 37 % 11) / 22
            let down = CGFloat(row) + CGFloat(index * 53 % 13) / 26
            return (index, CGRect(x: cell * across, y: cell * down, width: CGFloat(12 + index * 29 % 17), height: CGFloat(10 + index * 31 % 19)))
        }
        index = SpatialIndex(items)
        points = (1...64).map { (step: Int) -> CGPoint in
            let turn = CGFloat(step) * 0.618_033_988_75
            let across = turn.truncatingRemainder(dividingBy: 1)
            let down = (turn * 1.7).truncatingRemainder(dividingBy: 1)
            return CGPoint(x: extent * across, y: extent * down)
        }
    }

    var nearest: [CGFloat] { points.map { point in index.nearest(to: point)?.distance ?? .infinity } }

    var nearestByScan: [CGFloat] {
        points.map { point in
            items.lazy.map { item in
                let dx = max(item.bounds.minX - point.x, 0, point.x - item.bounds.maxX)
                let dy = max(item.bounds.minY - point.y, 0, point.y - item.bounds.maxY)
                return (dx * dx + dy * dy).squareRoot()
            }.min() ?? .nan
        }
    }
}

private struct Roles: Sendable {
    let palette = Palette.default.resolved(for: .dark)
    let overrides: [SolvedColorScheme.Role: SIMD4<Float>] = [.accent: .zero, .primary: SIMD4(1.25, -0.125, 0.5, 0.375)]
    let requested: [SolvedColorScheme.Role]

    init(cycling roles: [SolvedColorScheme.Role], count: Int) { requested = (0..<count).map { index in roles[index % roles.count] } }

    var read: [(color: PerceptualColor?, override: SIMD4<Float>?)] {
        let uniforms = ThemeUniforms(palette: palette, overrides: overrides, cornerRadius: 14, hairlineWidth: 0.5, contrastScale: 1, pixelScale: 2)
        return requested.map { role in (uniforms.colors[role], uniforms.overrides[role]) }
    }
}

private func filledHeight(_ width: CGFloat) -> CGFloat {
    let filled = tags.reduce((lines: 1, used: CGFloat.zero)) { row, tag in
        let used: CGFloat = row.used + tag.width
        return used <= width ? (row.lines, used) : (row.lines + 1, tag.width)
    }
    return rowHeight * CGFloat(filled.lines)
}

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

// --- [VIEWS]

@MainActor private final class Observed<Value> {
    var value: Value

    init(_ value: Value) { self.value = value }
}

private struct Tags: View {
    let height = Observed(CGFloat.zero)
    var width: CGFloat = 900

    var body: some View {
        FlowLayout(spacing: 0, lineSpacing: 0) { ForEach(tags, id: \.id) { tag in Color.clear.frame(width: tag.width, height: rowHeight) } }.frame(width: width).onGeometryChange(for: CGFloat.self) {
            geometry in
            geometry.size.height
        } action: { measured in
            height.value = measured
        }
    }
}

private struct Commands: View {
    struct Command: Identifiable { let id: Int }

    let lit = Observed(Set<Int>())
    let outline: Outline<Command>
    var highlighted: Int?

    var body: some View { ListBox(outline, highlighted: .constant(highlighted), activate: { _ in }, row: label) }

    private func label(_ command: Command, _ isHighlighted: Bool) -> some View {
        Text(verbatim: "Command \(command.id)").onGeometryChange(for: Int?.self) { geometry in
            let shown = geometry.bounds(of: .scrollView)?.intersection(CGRect(origin: .zero, size: geometry.size)) ?? .null
            return isHighlighted && shown.width * shown.height > 0 ? command.id : nil
        } action: { id in
            switch id {
            case let id?: lit.value.insert(id)
            case nil: return
            }
        }
    }
}

private struct Graph: View {
    let origin = Observed<CGPoint?>(nil)
    let model: GraphModel<Int, Int, Int, Int>
    let resting: CanvasViewport
    var panned: CGSize = .zero

    var body: some View {
        GraphCanvas(
            model: .constant(model), viewport: .constant(resting.translated(by: panned)), connections: .init(makeEdgeID: { source, _ in source }),
            nodeLabel: { node in Text(verbatim: "Node \(node.id)") }, nodeContent: card)
    }

    @ViewBuilder private func card(_ node: GraphNodeSpec<Int, Int, Int>, _: GraphNodeState, _: Bool) -> some View {
        switch node.id {
        case 0:
            Color.clear.onGeometryChange(for: CGPoint.self) { geometry in
                geometry.frame(in: .global).origin
            } action: { point in
                origin.value = point
            }
        default: Color.clear
        }
    }
}

// --- [WINDOWS]

@MainActor private final class Window<Content: View> {
    private struct Root: View {
        let content: Content

        var body: some View {
            content.environment(\.theme, Theme()).environment(\.locale, locale).environment(\.timeZone, .gmt).environment(\.layoutDirection, .leftToRight).environment(\.colorScheme, .dark)
                .environment(\.displayScale, 2).dynamicTypeSize(.large)
        }
    }

    private let host: NSHostingView<Root>
    private let window: NSWindow

    init(
        _ content: Content, size: CGSize = CGSize(width: 800, height: 600),
        in make: (CGRect) -> NSWindow = { frame in NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true) }
    ) {
        host = NSHostingView(rootView: Root(content: content))
        window = make(CGRect(origin: .zero, size: size))
        window.appearance = NSAppearance(named: .darkAqua)
        window.isExcludedFromWindowsMenu = true
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        host.userInterfaceLayoutDirection = .leftToRight
        window.contentView = host
        layOut()
    }

    var content: Content {
        get { host.rootView.content }
        set {
            host.rootView = Root(content: newValue)
            host.layoutSubtreeIfNeeded()
        }
    }

    var textView: NSTextView? { Self.textView(in: host) }

    func layOut() {
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
    }

    func close() {
        window.contentView = nil
        window.close()
    }

    private static func textView(in view: NSView) -> NSTextView? { view as? NSTextView ?? view.subviews.lazy.compactMap(textView).first }
}

@MainActor private final class Editing {
    private let source: String
    private let middle: Int
    private let document: EditorDocument
    let window: Window<CodeEditor>
    private let view: NSTextView

    init(bytes: Int) throws(CocoaError) {
        let line = "    let total = values.reduce(0) { sum, value in sum + value }\n"
        let (lines, padding) = bytes.quotientAndRemainder(dividingBy: line.utf8.count)
        source = String(repeating: line, count: lines) + String(repeating: " ", count: padding)
        middle = source.utf16.count / 2
        document = EditorDocument(source)
        document.undoManager.levelsOfUndo = 2
        window = Window(CodeEditor("Source", session: EditorSession(document: document)))
        switch window.textView {
        case let editor?: view = editor
        case nil:
            window.close()
            throw CocoaError(.featureUnsupported)
        }
    }

    func typeAndDelete() -> (first: Int, second: Int, inserted: Int?, deleted: Int?, unit: UInt16?) {
        let before = document.revision
        view.insertText("x", replacementRange: NSRange(location: middle, length: 0))
        let revision = document.revision
        let storage = unsafe view.textStorage
        let (length, unit) = (storage?.length, storage?.mutableString.character(at: middle))
        view.insertText("", replacementRange: NSRange(location: middle, length: 1))
        let restored = unsafe view.textStorage?.length
        return (revision - before, document.revision - revision, length, restored, unit)
    }

    var isRestored: Bool { document.text.utf8.elementsEqual(source.utf8) }
}

private final class ShownPanel: NSPanel {
    override var isVisible: Bool { true }
    override var isKeyWindow: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

@MainActor private final class Notices {
    private let overlays = OverlayController(host: .headless)
    private let notice = Overlay(.toast) { $0.queue.waitingLimit = .max }
    private let window: Window<WindowRoot<Color>>

    init() async throws(CancellationError) {
        let events = overlays.events()
        window = Window(WindowRoot(overlays: overlays) { Color.clear }) { frame in ShownPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true) }
        switch (await events.contains(.attached), Task.isCancelled) {
        case (true, false): return
        default:
            close()
            throw CancellationError()
        }
    }

    func close() {
        overlays.invalidate()
        window.close()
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

// --- [BENCHMARKS] ----------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    [100, 100_000].forEach { count in
        BenchmarkCase("find-nearest", "scattered", count, "rectangles", moves: [.instructions, .timed], input: { Lookup(rectangles: $0) }, run: .synchronous(\.nearest)) { lookup, found in
            found.elementsEqual(lookup.nearestByScan) { nearest, wanted in abs(nearest - wanted) < 1e-9 }
        }.register()
    }

    let widths: [CGFloat] = [600, 900]
    BenchmarkCase(
        "flow-tags", "resized", tags.count, "tags", moves: [.instructions, .timed], input: { @MainActor _ in Window(Tags(), size: CGSize(width: 1_000, height: 4_000)) },
        run: .onMainActor { window in
            widths.map { width in
                window.content.width = width
                return window.content.height.value
            }
        }
    ) { _, heights in heights == widths.map(filledHeight) }.register { window in await window.close() }

    let rows = [1, 2]
    BenchmarkCase(
        "step-list", "arrow", 10_000, "rows", moves: [.instructions, .timed],
        input: { @MainActor count in Window(Commands(outline: Outline((0..<count).map(Commands.Command.init))), size: CGSize(width: 320, height: 480)) },
        run: .onMainActor { (window: Window<Commands>) -> [Set<Int>] in
            rows.map { row in
                window.content.lit.value = []
                window.content.highlighted = row
                return window.content.lit.value
            }
        }
    ) { _, lit in lit.elementsEqual(rows) { visible, row in visible == [row] } }.register { window in await window.close() }

    [4, 256].forEach { count in
        BenchmarkCase("show-notices", "burst", count, "notices", moves: [.instructions, .timed], input: { _ in try await Notices() }, run: .onMainActor { notices in notices.show(count) }) {
            _, counts in counts == [Overlay.toast.queue.capacity, count]
        }.register { notices in await notices.close() }
    }

    let pan = CGSize(width: 40, height: 24)
    [16, 1_024].forEach { nodes in
        BenchmarkCase(
            "pan-graph", "chained", nodes, "nodes", moves: [.instructions, .timed],
            input: { @MainActor nodes in
                let size = CGSize(width: 1_000, height: 700)
                let resting =
                    switch CanvasViewport(viewportSize: size) {
                    case let viewport?: viewport
                    case nil: throw CocoaError(.featureUnsupported)
                    }
                return Window(Graph(model: chain(nodes), resting: resting), size: size)
            },
            run: .onMainActor { window in
                [pan, .zero].map { (panned: CGSize) -> CGPoint? in
                    window.content.origin.value = nil
                    window.content.panned = panned
                    return window.content.origin.value
                }
            }
        ) { _, origins in
            let measured = origins.compactMap(\.self)
            return measured.count == 2 && CGSize(width: measured[0].x - measured[1].x, height: measured[0].y - measured[1].y) == pan
        }.register { window in await window.close() }
    }

    let requests: KeyValuePairs<String, [SolvedColorScheme.Role]> = ["accent": [.accent], "cycled": SolvedColorScheme.Role.allCases]
    requests.forEach { regime, roles in
        BenchmarkCase("theme-roles", regime, 1_024, "roles", input: { count in Roles(cycling: roles, count: count) }, run: .synchronous(\.read)) { fixture, read in
            fixture.requested.elementsEqual(read) { role, entry in entry.color == fixture.palette[role] && entry.override == fixture.overrides[role] }
        }.register()
    }

    [100_000, 10_000_000].forEach { (bytes: Int) in
        let expected: (Int, Int, Int?, Int?, UInt16?) = (1, 1, bytes + 1, bytes, "x".utf16.first)
        BenchmarkCase(
            "type-character", "middle", bytes, "bytes", moves: [.counted, .timed], input: { bytes in try await Editing(bytes: bytes) },
            run: .onMainActor { (editing: Editing) in editing.typeAndDelete() }
        ) { editing, edit in await editing.isRestored && edit == expected }.register { editing in await editing.window.close() }
    }

    BenchmarkCase(
        "append-series", "interleaved", 10_000, "samples", moves: [.instructions, .counted],
        input: { count in
            let positions = 0..<(count / 2)
            let batch = 100
            let first = positions.map { ChartSeries<Double>.Sample(Double($0), 2) }
            let second = positions.map { ChartSeries<Double>.Sample(Double($0), 7) }
            let batches = stride(from: 0, to: positions.count, by: batch).map { start in positions[start...].prefix(batch) }
            return (first: first, second: second, batches: batches)
        },
        run: .synchronous { samples in
            samples.batches.reduce(into: ChartData<Double>([ChartSeries("A", samples: [], id: 0), ChartSeries("B", samples: [], id: 1)])) { data, batch in
                data.append(samples.second[batch], to: 1)
                data.append(samples.first[batch], to: 0)
            }
        }
    ) { samples, data in
        let whole = FloatingPointFormatStyle<Double>.number.locale(locale).precision(.fractionLength(0))
        func readings(_ data: ChartData<Double>) -> SeriesReadings<Double> {
            SeriesReadings(data, positions: .init("Input", format: whole), values: .init("Weight", format: whole), calendar: Calendar(identifier: .gregorian))
        }
        let appended = readings(data)
        let entire = readings([ChartSeries("A", samples: samples.first, id: 0), ChartSeries("B", samples: samples.second, id: 1)])
        let expected = [ChartReading.Entry(name: "A", text: "2"), ChartReading.Entry(name: "B", text: "7")]
        return samples.first.indices.allSatisfy { index in
            let reading = appended.reading(of: Double(index), in: locale)
            return reading?.entries == expected && reading == entire.reading(of: Double(index), in: locale)
        }
    }.register()
}
