internal import BenchmarkSupport
internal import CoreGraphics
internal import Desktop

// --- [INPUTS] --------------------------------------------------------------------------

private let display = CGRect(x: 0, y: 0, width: 3_840, height: 2_160)
private let gap: CGFloat = 8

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
    let ys: [CGFloat] = Set(obstacles.flatMap { obstacle in [obstacle.minY, obstacle.maxY] }).union([display.minY, display.maxY]).sorted()
    let areas = xs.indices.flatMap { (left: Int) -> [CGFloat] in
        xs[(left + 1)...].map { (right: CGFloat) -> CGFloat in
            let blocking = obstacles.filter { obstacle in obstacle.minX < right && obstacle.maxX > xs[left] }
            let heights = ys.lazy.map { top in
                let bottom = blocking.lazy.filter { obstacle in obstacle.maxY > top }.map(\.minY).min() ?? display.maxY
                return max(0, bottom - top)
            }
            return (right - xs[left]) * (heights.max() ?? 0)
        }
    }
    return areas.max() ?? 0
}

private func fillsDisplay(_ frames: [CGRect]) -> Bool {
    let area = frames.reduce(CGFloat.zero) { total, frame in total + (frame.width + gap) * (frame.height + gap) }
    let whole: CGFloat = (display.width + gap) * (display.height + gap)
    return frames.allSatisfy(display.contains) && abs(area - whole) < 1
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

private struct Swipe: Sendable {
    let strip: StripWorkspace<Int>
    let windows: Set<Int>
    let offsets: [Double]

    init(columns count: Int) {
        let columns = (0..<count).map { index in StripColumn(members: [2 * index, 2 * index + 1], width: .points(value: Double(columnWidth(index)))) }
        strip = StripWorkspace(columns: columns, in: display.size, policy: StripLayoutPolicy(axis: .horizontal, gap: Double(gap)))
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

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    [8, 64].forEach { count in
        BenchmarkCase("fill-free-space", "overlapping", count, "windows", moves: [.instructions, .counted, .timed], input: windows) { obstacles in
            WindowPlacement(.fill(avoiding: obstacles), in: display, minimumSize: .zero)?.frame
        } check: { obstacles, frame in
            let frame = frame ?? .null
            let covered = obstacles.contains { obstacle in obstacle.insetBy(dx: 1e-6, dy: 1e-6).intersects(frame) }
            let missing = largestFreeArea(avoiding: obstacles) - frame.width * frame.height
            return !covered && display.contains(frame) && abs(missing) < 1
        }.register()
        BenchmarkCase("drag-window", "balanced", count, "windows", moves: [.instructions, .counted, .timed]) { count in
            let root = (1...count).reduce(TilingWorkspace<Int>()) { workspace, id in workspace.inserting(id, beside: id > 1 ? id / 2 : nil, axis: id.isMultiple(of: 2) ? .horizontal : .vertical) }
                .balancing().root
            let placed = root?.frames(in: display, gap: Double(gap)) ?? [:]
            let frames = (1...count).compactMap { id in placed[id] }
            let dividers = frames.map { (frame: CGRect) -> CGPoint in CGPoint(x: frame.maxX + gap / 2, y: frame.midY) }.filter { point in point.x < display.maxX }
            let centers = frames.map { (frame: CGRect) -> CGPoint in CGPoint(x: frame.midX, y: frame.midY) }
            return (root: root, zones: ZoneLayout(name: "zones", kind: .priorityGrid(count: 8)), dividers: Array(dividers.prefix(16)), centers: Array(centers.prefix(16)))
        } run: { input in
            (input.dividers + input.centers).map { point in
                let isOnDivider = input.root?.divider(at: point, in: display, gap: Double(gap)) != nil
                return (isOnDivider: isOnDivider, zone: input.zones.selectZone(at: point, in: display), frames: input.root?.frames(in: display, gap: Double(gap)) ?? [:])
            }
        } check: { input, steps in
            let onDivider = steps.map(\.isOnDivider)
            let expected = Array(repeating: true, count: input.dividers.count) + Array(repeating: false, count: input.centers.count)
            return onDivider == expected && steps.allSatisfy { step in step.zone != nil && step.frames.count == count && fillsDisplay(Array(step.frames.values)) }
        }.register()
    }
    let columns = 32
    BenchmarkCase("swipe-strip", "scrolled", columns, "columns", moves: [.instructions, .counted, .timed], input: { Swipe(columns: $0) }, run: \.frames) { swipe, frames in
        frames.elementsEqual(swipe.offsets) { observed, offset in observed == stripFrames(columns, at: offset) }
    }.register()
}
