public import CoreGraphics

// --- [MODELS] --------------------------------------------------------------------------

public struct TileEntry<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public let id: WindowID
    public let currentFrame: CGRect
    public let minSize: CGSize
    public let maxSize: CGSize?

    public init(id: WindowID, currentFrame: CGRect = .zero, minSize: CGSize = .zero, maxSize: CGSize? = nil) {
        self.id = id
        self.currentFrame = currentFrame
        self.minSize = minSize
        self.maxSize = maxSize
    }
}

public struct SpanConstraint: Hashable, Codable, Sendable {
    public let min: Double
    public let max: Double?

    public init(min: Double = 0, max: Double? = nil) {
        self.min = min
        self.max = max
    }

    public func clamped(_ value: Double) -> Double {
        let lower = Swift.max(min, value)
        return max.map { upper in Swift.min(lower, upper) } ?? lower
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum GridTileSolver: Sendable {
    public static func allocateSpans(total: Double, constraints: [SpanConstraint], gap: Double = 0) -> [Double] {
        guard !constraints.isEmpty else { return [] }
        let usable = max(0, total - gap * Double(constraints.count - 1))
        let target = binarySearchSpan(targetSum: usable, constraints: constraints, low: 0, high: usable, iteration: 0)
        return constraints.map { constraint in constraint.clamped(target) }
    }

    public static func tileAll<WindowID: Hashable & Sendable>(
        _ entries: [TileEntry<WindowID>],
        in bounds: CGRect,
        columns: Int? = nil,
        gap: Double = 0,
    ) -> [WindowID: CGRect] {
        guard !entries.isEmpty else { return [:] }
        let root = Double(entries.count).squareRoot()
        let defaultColumns = Int(root.rounded(.up))
        let colCount = max(1, min(entries.count, columns ?? defaultColumns))
        let rows = stride(from: 0, to: entries.count, by: colCount).map { start in
            Array(entries[start..<min(entries.count, start + colCount)])
        }
        let rowConstraints = rows.map { row in
            SpanConstraint(
                min: Double(row.map(\.minSize.height).max() ?? 0),
                max: row.compactMap { entry in entry.maxSize.map { size in Double(size.height) } }.min(),
            )
        }
        let rowHeights = allocateSpans(total: bounds.height, constraints: rowConstraints, gap: gap)
        let rowOrigins = DisplayFrame.cumulativeOffsets(for: rowHeights, start: bounds.minY, gap: gap)
        let pairs = zip(rows.indices, rows).flatMap { rowIndex, row -> [(WindowID, CGRect)] in
            let rowY = rowOrigins[rowIndex]
            let rowH = rowHeights[rowIndex]
            let colConstraints = row.map { entry in
                SpanConstraint(min: Double(entry.minSize.width), max: entry.maxSize.map { size in Double(size.width) })
            }
            let colWidths = allocateSpans(total: bounds.width, constraints: colConstraints, gap: gap)
            let colOrigins = DisplayFrame.cumulativeOffsets(for: colWidths, start: bounds.minX, gap: gap)
            return zip(row.indices, row).map { colIndex, entry in
                (entry.id, CGRect(x: colOrigins[colIndex], y: rowY, width: colWidths[colIndex], height: rowH))
            }
        }
        return Dictionary(uniqueKeysWithValues: pairs)
    }

    public static func tileRows<WindowID: Hashable & Sendable>(
        _ entries: [TileEntry<WindowID>],
        in bounds: CGRect,
        gap: Double = 0,
    ) -> [WindowID: CGRect] {
        tileAll(entries, in: bounds, columns: 1, gap: gap)
    }

    public static func tileColumns<WindowID: Hashable & Sendable>(
        _ entries: [TileEntry<WindowID>],
        in bounds: CGRect,
        gap: Double = 0,
    ) -> [WindowID: CGRect] {
        tileAll(entries, in: bounds, columns: max(1, entries.count), gap: gap)
    }

    public static func cascadeAll<WindowID: Hashable & Sendable>(
        _ entries: [TileEntry<WindowID>],
        in bounds: CGRect,
        offset: CGVector = CGVector(dx: 28, dy: 28),
        defaultSize: CGSize? = nil,
    ) -> [WindowID: CGRect] {
        guard !entries.isEmpty else { return [:] }
        let baseSize = defaultSize ?? CGSize(width: bounds.width * 0.65, height: bounds.height * 0.72)
        let spanX = (bounds.width - min(baseSize.width, bounds.width)) / max(1, offset.dx)
        let spanY = (bounds.height - min(baseSize.height, bounds.height)) / max(1, offset.dy)
        let maxStepsX = max(1, Int(spanX.rounded(.down)))
        let maxStepsY = max(1, Int(spanY.rounded(.down)))
        let cycle = max(1, min(maxStepsX, maxStepsY))
        return Dictionary(
            uniqueKeysWithValues: zip(entries.indices, entries).map { index, entry in
                let step = Double(index % cycle)
                let width = min(bounds.width, max(entry.minSize.width, baseSize.width))
                let height = min(bounds.height, max(entry.minSize.height, baseSize.height))
                let x = min(bounds.maxX - width, bounds.minX + step * offset.dx)
                let y = min(bounds.maxY - height, bounds.minY + step * offset.dy)
                return (entry.id, CGRect(x: x, y: y, width: width, height: height))
            }
        )
    }

    public static func reverseFrames<WindowID: Hashable & Sendable>(
        _ entries: [TileEntry<WindowID>]
    ) -> [WindowID: CGRect] {
        let frames = entries.map(\.currentFrame).reversed()
        return Dictionary(uniqueKeysWithValues: zip(entries.map(\.id), frames))
    }

    // --- [SPAN_ALLOCATION]

    private static func binarySearchSpan(
        targetSum: Double,
        constraints: [SpanConstraint],
        low: Double,
        high: Double,
        iteration: Int,
    ) -> Double {
        guard iteration < 48, high - low > 1e-4 else { return (low + high) / 2 }
        let mid = (low + high) / 2
        let sum = constraints.reduce(0) { total, constraint in total + constraint.clamped(mid) }
        guard abs(sum - targetSum) > 1e-4 else { return mid }
        return binarySearchSpan(
            targetSum: targetSum,
            constraints: constraints,
            low: sum < targetSum ? mid : low,
            high: sum < targetSum ? high : mid,
            iteration: iteration + 1,
        )
    }
}
