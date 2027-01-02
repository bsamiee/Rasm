internal import AppKit
internal import BenchmarkSupport
internal import CoreGraphics
internal import Desktop
internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private let display = CGRect(x: 0, y: 0, width: 3_840, height: 2_160)
private let gap: CGFloat = 8

private struct Drag: Sendable {
    let root: TilingNode<Int>?
    let zones = ZoneLayout(name: "zones", kind: .priorityGrid(count: priorityZones.count))
    let points: [CGPoint]
    let dividers: Int

    init(windows count: Int) {
        root =
            (1...count).reduce(TilingWorkspace<Int>()) { workspace, id in workspace.inserting(id, beside: id > 1 ? id / 2 : nil, axis: id.isMultiple(of: 2) ? .horizontal : .vertical) }.balancing()
            .root
        let placed = root?.layout(in: display, gap: CGSize(width: gap, height: gap)).frames ?? [:]
        let frames = (1...count).compactMap { id in placed[id] }
        let samples = 16
        let hits = frames.map { (frame: CGRect) -> CGPoint in CGPoint(x: frame.maxX + gap / 2, y: frame.midY) }.filter { point in point.x < display.maxX }.prefix(samples)
        let centers = frames.prefix(samples).map { (frame: CGRect) -> CGPoint in CGPoint(x: frame.midX, y: frame.midY) }
        points = Array(hits) + centers
        dividers = hits.count
    }

    var layout: (frames: [Int: CGRect], steps: [(isOnDivider: Bool, zone: Int?)]) {
        let resolved = zones.resolved(in: display)
        let tiles = root?.layout(in: display, gap: CGSize(width: gap, height: gap))
        let steps = points.map { point in (isOnDivider: tiles?.divider(at: point) != nil, zone: resolved.selectZone(at: point)) }
        return (tiles?.frames ?? [:], steps)
    }
}

private struct Swipe: Sendable {
    let strip: StripWorkspace<Int>
    let windows: Set<Int>
    let offsets: [Double]

    init(columns count: Int) {
        let columns = (0..<count).map { index in StripColumn(members: [2 * index, 2 * index + 1], width: .points(value: Double(columnWidth(index)))) }
        strip = StripWorkspace(columns: columns, in: display.size, policy: StripLayoutPolicy(axis: .horizontal, gap: CGSize(width: gap, height: gap)))
        windows = Set(0..<2 * count)
        offsets = (0..<32).map { step in Double(37 * step) }
    }

    var frames: [[Int: CGRect]] {
        var solved = strip.geometry()
        return offsets.map { offset in
            solved = strip.scrolling(to: StripViewport(offset: offset)).retaining(windows.contains).geometry(reusing: solved)
            return solved.frames(from: display.origin, at: offset)
        }
    }
}

private struct Routing: Equatable, Sendable {
    static let policy = WheelRoutingPolicy(momentumHandoff: .milliseconds(100))
    static let packets: [(timing: WheelEvent.Timing, over: Int)] = [
        (.init(direct: .began, timestamp: .zero), 1), (.init(direct: [], timestamp: .milliseconds(200)), 2), (.init(direct: .changed, timestamp: .milliseconds(500)), 3),
        (.init(direct: .ended, timestamp: .seconds(1)), 3), (.init(direct: [], timestamp: .milliseconds(1_100), momentum: .began), 3),
        (.init(direct: [], timestamp: .milliseconds(1_200), momentum: .ended), 3)
    ]

    var recipients = Array(repeating: 0, count: packets.count)
    var offers = 0
    var starts = 0
    var held = 0

    mutating func route() {
        var capture: WheelCapture<Int>?
        Self.packets.enumerated().forEach { place, packet in
            let routed = packet.timing.route(capture, policy: Self.policy) { _ in
                offers += 1
                return packet.over
            }
            capture = routed.capture
            recipients[place] += routed.owner ?? 0
            starts += routed.startsSequence ? 1 : 0
        }
        held += capture == nil ? 0 : 1
    }
}

private func windows(_ count: Int) -> [CGRect] {
    (0..<count).map { (index: Int) -> CGRect in
        let width = CGFloat(180 + index * 97 % 460)
        let height = CGFloat(140 + index * 61 % 320)
        let x = CGFloat(index * 211).truncatingRemainder(dividingBy: display.width - width)
        let y = CGFloat(index * 137).truncatingRemainder(dividingBy: display.height - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

private func largestFreeArea(avoiding obstacles: [CGRect]) -> CGFloat {
    let xs: [CGFloat] = Set(obstacles.flatMap { obstacle in [obstacle.minX, obstacle.maxX] }).union([display.minX, display.maxX]).sorted()
    let ordered = obstacles.sorted { first, second in first.minY < second.minY }
    let areas = xs.indices.lazy.flatMap { left in
        xs[(left + 1)...].lazy.map { right -> CGFloat in
            let blocking = ordered.lazy.filter { obstacle in obstacle.minX < right && obstacle.maxX > xs[left] }
            let span = blocking.reduce((edge: display.minY, largest: CGFloat.zero)) { span, obstacle in (max(span.edge, obstacle.maxY), max(span.largest, obstacle.minY - span.edge)) }
            return (right - xs[left]) * max(span.largest, display.maxY - span.edge)
        }
    }
    return areas.max() ?? 0
}

private func overlaps(_ frame: CGRect, _ other: CGRect) -> Bool {
    let shared = frame.intersection(other)
    return min(shared.width, shared.height) > 0
}

private func fillsDisplay(_ layout: [Int: CGRect], count: Int) -> Bool {
    let frames = Array(layout.values)
    let area = frames.reduce(CGFloat.zero) { total, frame in total + (frame.width + gap) * (frame.height + gap) }
    let whole: CGFloat = (display.width + gap) * (display.height + gap)
    return Set(layout.keys) == Set(1...count) && abs(area - whole) < 1
        && frames.enumerated().allSatisfy { index, frame in !frame.isEmpty && display.contains(frame) && frames[..<index].allSatisfy { other in !overlaps(frame, other) } }
}

private let priorityZones: [CGRect] = {
    let cells: [(CGFloat, CGFloat, CGFloat)] = [(0, 0, 1), (1, 0, 3), (2, 0, 3), (3, 0, 1), (0, 1, 1), (3, 1, 1), (0, 2, 1), (3, 2, 1)]
    let size = CGSize(width: display.width / 4, height: display.height / 3)
    let spacing: CGFloat = 16
    let outer = display.insetBy(dx: spacing, dy: spacing)
    return cells.map { column, row, rows in
        let region = CGRect(x: display.minX + size.width * column, y: display.minY + size.height * row, width: size.width, height: size.height * rows)
        return region.insetBy(dx: spacing / 2, dy: spacing / 2).intersection(outer)
    }
}()

private func priorityZone(at point: CGPoint) -> Int? {
    let hits = priorityZones.indices.filter { priorityZones[$0].insetBy(dx: -20, dy: -20).contains(point) }
    func area(_ index: Int) -> CGFloat { priorityZones[index].width * priorityZones[index].height }
    return hits.map(area).min().flatMap { smallest in hits.first { area($0) <= smallest + 0.5 } }
}

private func columnWidth(_ index: Int) -> CGFloat { CGFloat(640 + index * 7 % 5 * 80) }

private func stripFrames(_ count: Int, at offset: Double) -> [Int: CGRect] {
    let height: CGFloat = (display.height - gap) / 2
    let columns = sequence(first: (index: 0, start: -CGFloat(offset))) { column in (index: column.index + 1, start: column.start + columnWidth(column.index) + gap) }
    let frames = columns.prefix(count).flatMap { index, start -> [(Int, CGRect)] in
        let upper = CGRect(x: start, y: 0, width: columnWidth(index), height: height)
        return [(2 * index, upper), (2 * index + 1, upper.offsetBy(dx: 0, dy: height + gap))]
    }
    return Dictionary(uniqueKeysWithValues: frames)
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    [8, 64].forEach { count in
        BenchmarkCase(
            "fill-free-space", "overlapping", count, "windows", input: windows, run: .synchronous { obstacles in WindowPlacement(.fill(avoiding: obstacles), in: display, minimumSize: .zero)?.frame }
        ) { obstacles, frame in
            let frame = frame ?? .null
            let covered = obstacles.contains { obstacle in overlaps(frame, obstacle) }
            let missing = largestFreeArea(avoiding: obstacles) - frame.width * frame.height
            return !covered && display.contains(frame) && abs(missing) < 1
        }.register()
        BenchmarkCase("drag-window", "balanced", count, "windows", input: { Drag(windows: $0) }, run: .synchronous(\.layout)) { input, result in
            fillsDisplay(result.frames, count: count) && input.dividers > 0
                && result.steps.elementsEqual(input.points.indices) { step, index in step.isOnDivider == (index < input.dividers) && step.zone == priorityZone(at: input.points[index]) }
        }.register()
    }
    let columns = 32
    BenchmarkCase("swipe-strip", "scrolled", columns, "columns", input: { Swipe(columns: $0) }, run: .synchronous(\.frames)) { swipe, frames in
        frames.elementsEqual(swipe.offsets) { observed, offset in observed == stripFrames(columns, at: offset) }
    }.register()
    BenchmarkCase(
        "route-wheel", "interleaved", 128 * Routing.packets.count, "packets", input: { count in count / Routing.packets.count },
        run: .synchronous { gestures in (0..<gestures).reduce(into: Routing()) { routing, _ in routing.route() } }
    ) { gestures, routing in routing == Routing(recipients: [1, 2, 1, 1, 1, 1].map { owner in owner * gestures }, offers: 2 * gestures, starts: 2 * gestures) }.register()
}
