internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Desktop

// --- [FIXTURES] ------------------------------------------------------------------------

private let displayBounds = CGRect(x: 0, y: 0, width: 3_840, height: 2_160)
private let probes: [CGPoint] = (0..<32).map { index in
    let turn = Double(index) * 0.618_033_988_75
    return CGPoint(x: 40 + (displayBounds.width - 80) * turn.truncatingRemainder(dividingBy: 1), y: 40 + (displayBounds.height - 80) * (turn * 1.7).truncatingRemainder(dividingBy: 1))
}

private func obstacles(_ count: Int) -> [CGRect] {
    (0..<count).map { index in
        let size = CGSize(width: 180 + Double(index * 97 % 460), height: 140 + Double(index * 61 % 320))
        return CGRect(
            origin: CGPoint(
                x: Double(index * 211).truncatingRemainder(dividingBy: displayBounds.width - size.width), y: Double(index * 137).truncatingRemainder(dividingBy: displayBounds.height - size.height)),
            size: size)
    }
}

private func largestClearArea(avoiding obstacles: [CGRect]) -> CGFloat {
    let xs = Set([displayBounds.minX, displayBounds.maxX] + obstacles.flatMap { rect in [rect.minX, rect.maxX] }).sorted()
    let ys = Set([displayBounds.minY, displayBounds.maxY] + obstacles.flatMap { rect in [rect.minY, rect.maxY] }).sorted()
    return xs.enumerated().reduce(0) { best, left in
        xs.dropFirst(left.offset + 1).reduce(best) { best, right in
            let column = obstacles.filter { rect in rect.minX < right && rect.maxX > left.element }
            return ys.enumerated().reduce(best) { best, top in
                let floor = column.filter { rect in rect.maxY > top.element }.map(\.minY).min().map { edge in max(top.element, edge) } ?? displayBounds.maxY
                return max(best, (right - left.element) * (floor - top.element))
            }
        }
    }
}

private func tiling(_ count: Int) -> TilingWorkspace<Int> {
    (1...count).reduce(TilingWorkspace<Int>()) { workspace, id in workspace.inserting(id, beside: id > 1 ? id / 2 : nil, axis: id.isMultiple(of: 2) ? .horizontal : .vertical, ratio: 0.48) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    [8, 64].forEach { count in
        Benchmark("WindowPlacement.fill", configuration: .init(tags: ["obstacles": "\(count)"])) { _, avoided in
            blackHole(WindowPlacement(.fill(avoiding: avoided), in: displayBounds, minimumSize: .zero))
        } setup: {
            let avoided = obstacles(count)
            let filled = WindowPlacement(.fill(avoiding: avoided), in: displayBounds, minimumSize: .zero)?.frame
            precondition(filled.map { frame in frame.width * frame.height } ?? 0 == largestClearArea(avoiding: avoided), "The filled frame must be the largest clear one")
            return avoided
        }
        Benchmark("TilingNode.drag", configuration: .init(tags: ["windows": "\(count)"])) { _, dragged in
            probes.forEach { point in
                blackHole(dragged.root?.divider(at: point, in: displayBounds, gap: 8))
                blackHole(dragged.zones.selectZone(at: point, in: displayBounds))
                blackHole(dragged.root?.frames(in: displayBounds, gap: 8))
            }
        } setup: {
            (root: tiling(count).balancing().root, zones: ZoneLayout(name: "zones", kind: .priorityGrid(count: count)))
        }
    }
}
