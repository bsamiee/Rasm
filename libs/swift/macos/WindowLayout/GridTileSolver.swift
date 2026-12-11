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
        Swift.max(min, max.map { Swift.min(value, $0) } ?? value)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum GridTileSolver: Sendable {
    public static func allocateSpans(total: Double, constraints: [SpanConstraint], gap: Double = 0) -> [Double] {
        StripAxisSolver.solve(
            constraints.map { constraint in AxisSolveRequest(min: constraint.min, max: constraint.max ?? .infinity) },
            availableSpace: total,
            gap: gap,
            isTabbed: false,
        )
    }

    public static func tileAll<WindowID: Hashable & Sendable>(
        _ entries: [TileEntry<WindowID>],
        in bounds: CGRect,
        columns: Int? = nil,
        gap: Double = 0,
        padding: PaddingInsets = .zero,
    ) -> [WindowID: CGRect] {
        let bounds = padding.insetting(bounds)
        guard !entries.isEmpty, bounds.width > 0, bounds.height > 0 else { return [:] }
        let gap = max(0, gap)
        let root = Double(entries.count).squareRoot()
        let defaultColumns = Int(root.rounded(.up))
        let colCount = max(1, min(entries.count, columns ?? defaultColumns))
        let rows = Array(
            sequence(state: entries[...]) { remaining -> ArraySlice<TileEntry<WindowID>>? in
                guard !remaining.isEmpty else { return nil }
                let row = remaining.prefix(colCount)
                remaining = remaining.dropFirst(row.count)
                return row
            }
        )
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
            return row.enumerated().map { colIndex, entry in
                (entry.id, CGRect(x: colOrigins[colIndex], y: rowY, width: colWidths[colIndex], height: rowH))
            }
        }
        return Dictionary(uniqueKeysWithValues: pairs)
    }

    public static func tileActiveApp<WindowID: Hashable & Sendable>(
        _ entries: [TileEntry<WindowID>],
        activeWindowIDs: Set<WindowID>,
        in bounds: CGRect,
        columns: Int? = nil,
        gap: Double = 0,
        padding: PaddingInsets = .zero,
    ) -> [WindowID: CGRect] {
        tileAll(entries.filter { entry in activeWindowIDs.contains(entry.id) }, in: bounds, columns: columns, gap: gap, padding: padding)
    }

    public static func tileRows<WindowID: Hashable & Sendable>(
        _ entries: [TileEntry<WindowID>],
        in bounds: CGRect,
        gap: Double = 0,
        padding: PaddingInsets = .zero,
    ) -> [WindowID: CGRect] {
        tileAll(entries, in: bounds, columns: 1, gap: gap, padding: padding)
    }

    public static func tileColumns<WindowID: Hashable & Sendable>(
        _ entries: [TileEntry<WindowID>],
        in bounds: CGRect,
        gap: Double = 0,
        padding: PaddingInsets = .zero,
    ) -> [WindowID: CGRect] {
        tileAll(entries, in: bounds, columns: max(1, entries.count), gap: gap, padding: padding)
    }

    public static func cascadeAll<WindowID: Hashable & Sendable>(
        _ entries: [TileEntry<WindowID>],
        in bounds: CGRect,
        offset: CGVector = CGVector(dx: 28, dy: 28),
        defaultSize: CGSize? = nil,
    ) -> [WindowID: CGRect] {
        guard !entries.isEmpty else { return [:] }
        let baseSize = defaultSize ?? CGSize(width: bounds.width * 0.65, height: bounds.height * 0.72)
        let spanX = Double(max(0, bounds.width - baseSize.width) / max(1, abs(offset.dx)))
        let spanY = Double(max(0, bounds.height - baseSize.height) / max(1, abs(offset.dy)))
        let cycle = Int(min(spanX, spanY, Double(entries.count - 1)).rounded(.down)) + 1
        return Dictionary(
            uniqueKeysWithValues: zip(entries.indices, entries).map { index, entry in
                let step = Double(index % cycle)
                let width = min(bounds.width, max(entry.minSize.width, min(baseSize.width, entry.maxSize?.width ?? bounds.width)))
                let height = min(bounds.height, max(entry.minSize.height, min(baseSize.height, entry.maxSize?.height ?? bounds.height)))
                let originX = offset.dx >= 0 ? bounds.minX : bounds.maxX - width
                let originY = offset.dy >= 0 ? bounds.minY : bounds.maxY - height
                let x = min(bounds.maxX - width, max(bounds.minX, originX + step * offset.dx))
                let y = min(bounds.maxY - height, max(bounds.minY, originY + step * offset.dy))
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
}
