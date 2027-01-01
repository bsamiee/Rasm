public import CoreGraphics
internal import Encoding
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum OverlappingZonesAlgorithm: String, Hashable, Codable, Sendable, CaseIterable {
    case smallest
    case largest
    case positional
    case closestCenter
}

@MemberwiseInit(.public) public struct CanvasZoneModel: Hashable, Codable, Sendable {
    public let referenceSize: CGSize
    public let zones: [CGRect]

    fileprivate func resolved(in bounds: CGRect, gap: Double) -> [CGRect] {
        let reference = CGRect(origin: .zero, size: referenceSize)
        return referenceSize.isPositiveFinite
            ? zones.map { zone in
                switch zone.size.isPositiveFinite ? zone.mapped(from: reference, to: bounds) : nil {
                case let scaled?: scaled.insetBy(dx: min(scaled.width, gap) / 2, dy: min(scaled.height, gap) / 2)
                case nil: .zero
                }
            } : []
    }
}

@TaggedCodable public enum ZoneLayoutKind: Hashable, Sendable {
    public struct FocusMetrics: Hashable, Codable, Sendable {
        public static let standard = Self()

        public let sizeRatio: CGFloat
        public let maximumInset: CGFloat

        public init(sizeRatio: CGFloat = 0.4, maximumInset: CGFloat = 100) {
            self.sizeRatio = min(max(0.1, sizeRatio), 1)
            self.maximumInset = max(0, maximumInset)
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(sizeRatio: fields.decode(forKey: .sizeRatio, default: Self.standard.sizeRatio), maximumInset: fields.decode(forKey: .maximumInset, default: Self.standard.maximumInset))
        }
    }

    case blank
    case focus(count: Int, offset: Double, metrics: FocusMetrics = .standard)
    case columns(count: Int)
    case rows(count: Int)
    case grid(GridZoneModel)
    case priorityGrid(count: Int)
    case canvas(CanvasZoneModel)

    public var editableGrid: GridZoneModel? {
        switch self {
        case .columns(let count): .uniform(rows: 1, columns: count)
        case .rows(let count): .uniform(rows: count, columns: 1)
        case .grid(let grid): grid
        case .priorityGrid(let count): .priorityGrid(count: count)
        case .blank, .focus, .canvas: nil
        }
    }

    fileprivate func resolved(in bounds: CGRect, gap: Double) -> [CGRect] {
        switch self {
        case .blank: []
        case .focus(let count, let offset, let metrics): Self.cascade(count, offset: offset, in: bounds, metrics: metrics)
        case .columns(let count): Self.divisions(max(1, count), in: bounds, gap: gap)
        case .rows(let count): Self.divisions(max(1, count), in: bounds.facing(.down), gap: gap).map { rect in rect.facing(.down) }
        case .grid(let grid): grid.resolved(in: bounds, gap: gap)
        case .priorityGrid(let count): GridZoneModel.priorityGrid(count: count).resolved(in: bounds, gap: gap)
        case .canvas(let canvas): canvas.resolved(in: bounds, gap: gap)
        }
    }

    private static func cascade(_ count: Int, offset: Double, in bounds: CGRect, metrics: FocusMetrics) -> [CGRect] {
        let size = CGSize(width: bounds.width * metrics.sizeRatio, height: bounds.height * metrics.sizeRatio)
        let inset = CGSize(width: min(metrics.maximumInset, bounds.width - size.width), height: min(metrics.maximumInset, bounds.height - size.height))
        let steps = Double(max(2, count) - 1)
        let step = min(offset.isFinite ? max(0, offset) : 0, (bounds.width - size.width - inset.width) / steps, (bounds.height - size.height - inset.height) / steps)
        let first = CGRect(origin: CGPoint(x: bounds.minX + inset.width, y: bounds.minY + inset.height), size: size)
        return (0..<max(0, count)).map { index in first.offsetBy(dx: Double(index) * step, dy: Double(index) * step) }
    }

    private static func divisions(_ count: Int, in bounds: CGRect, gap: Double) -> [CGRect] {
        let spaces = Double(count) + 1
        let limit = bounds.width / spaces
        let gap = min(gap, limit, bounds.height / 2)
        let width = gap == limit ? 0 : (bounds.width - gap * spaces) / Double(count)
        let first = CGRect(x: bounds.minX + gap, y: bounds.minY + gap, width: width, height: bounds.height - gap * 2)
        return (0..<count).map { index in first.offsetBy(dx: Double(index) * (width + gap), dy: 0) }
    }
}

public struct ZoneLayout: Identifiable, Hashable, Codable, Sendable {
    public static let quickHotkeys = 0...9

    public struct Defaults: Hashable, Sendable {
        public static let standard = Self()

        public let sensitivityRadius: Double
        public let spacing: Double

        public init(sensitivityRadius: Double = 20, spacing: Double = 16) {
            self.sensitivityRadius = sensitivityRadius.isFinite ? max(0, sensitivityRadius) : 0
            self.spacing = spacing.isFinite ? max(0, spacing) : 0
        }
    }

    public let id: UUID
    public let name: String
    public let kind: ZoneLayoutKind
    public let sensitivityRadius: Double
    public let spacing: Double
    public internal(set) var quickHotkey: Int?
    public let overlappingAlgorithm: OverlappingZonesAlgorithm

    public init(
        name: String, kind: ZoneLayoutKind, id: UUID = UUID(), sensitivityRadius: Double = Defaults.standard.sensitivityRadius, spacing: Double? = nil, quickHotkey: Int? = nil,
        overlappingAlgorithm: OverlappingZonesAlgorithm = .smallest
    ) {
        let standard: Double =
            switch kind {
            case .canvas: 0
            case .blank, .focus, .columns, .rows, .grid, .priorityGrid: Defaults.standard.spacing
            }
        let metrics = Defaults(sensitivityRadius: sensitivityRadius, spacing: spacing ?? standard)
        (self.id, self.name, self.kind, self.sensitivityRadius, self.spacing) = (id, name, kind, metrics.sensitivityRadius, metrics.spacing)
        self.quickHotkey = quickHotkey.map { key in min(max(key, Self.quickHotkeys.lowerBound), Self.quickHotkeys.upperBound) }
        self.overlappingAlgorithm = overlappingAlgorithm
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            name: fields.decode(forKey: .name), kind: fields.decode(forKey: .kind), id: fields.decode(forKey: .id), sensitivityRadius: fields.decode(forKey: .sensitivityRadius),
            spacing: fields.decode(Double.self, forKey: .spacing), quickHotkey: fields.decode(forKey: .quickHotkey), overlappingAlgorithm: fields.decode(forKey: .overlappingAlgorithm))
    }

    public func resolved(in bounds: CGRect) -> Resolved { Resolved(self, in: bounds) }
}

extension ZoneLayout {
    public struct Resolved: Hashable, Sendable {
        public let layout: ZoneLayout
        public let bounds: CGRect
        public let rects: [CGRect]

        fileprivate init(_ layout: ZoneLayout, in bounds: CGRect) {
            (self.layout, self.bounds) = (layout, bounds)
            rects = bounds.isFiniteNonEmpty ? layout.kind.resolved(in: bounds, gap: layout.spacing) : []
        }

        public func rect(at index: Int) -> CGRect? { rects.element(at: index).flatMap { rect in rect.isFiniteNonEmpty ? rect : nil } }

        public func zones(at point: CGPoint, sensitivityRadius radius: Double? = nil) -> [Int] {
            let reach = max(0, radius ?? layout.sensitivityRadius)
            return point.isFinite ? rects.indices.filter { index in hits(index, at: point, reach: reach) } : []
        }

        public func selectZone(at point: CGPoint, cursorCycle: Int = 0, tieTolerance: CGFloat = 0.5) -> Int? {
            let indices = point.isFinite ? rects.indices : 0..<0
            let tolerance = max(0, tieTolerance)
            func matches(_ index: Int) -> Bool { hits(index, at: point, reach: layout.sensitivityRadius) }
            func least(_ score: (CGRect) -> CGFloat, breakingTie prefers: (CGRect, CGRect) -> Bool = { _, _ in true }) -> Int? {
                indices.reversed().lazy.filter(matches).reduce((zone: Int?.none, best: CGFloat.infinity)) { choice, index in
                    let rect = rects[index]
                    let value = score(rect)
                    return switch choice.zone {
                    case let prior? where value == choice.best && (value.isInfinite || tolerance == 0 && !value.isNormal): prefers(rect, rects[prior]) ? (index, value) : choice
                    case _ where value <= choice.best: (index, value)
                    case _ where value - choice.best <= tolerance: (index, choice.best)
                    default: choice
                    }
                }.zone
            }
            switch layout.overlappingAlgorithm {
            case .smallest: return least({ rect in rect.width * rect.height }, breakingTie: { candidate, prior in candidate.areaMagnitude <= prior.areaMagnitude })
            case .largest: return least({ rect in -rect.width * rect.height }, breakingTie: { candidate, prior in candidate.areaMagnitude >= prior.areaMagnitude })
            case .closestCenter: return least({ rect in hypot(rect.midX - point.x, rect.midY - point.y) })
            case .positional where cursorCycle == 0: return indices.first(where: matches)
            case .positional:
                let hits = zones(at: point)
                return hits.isEmpty ? nil : hits[Int(cursorCycle.magnitude % UInt(hits.count))]
            }
        }

        public func combinedZoneRange(from start: Int, to end: Int, minimumOverlap: CGFloat = 1) -> [Int] {
            let threshold = max(0, minimumOverlap)
            return rect(at: start).flatMap { first in rect(at: end).map(first.union) }.map { span in
                rects.indices.filter { index in
                    let overlap = rect(at: index)?.intersection(span) ?? .null
                    return min(overlap.width, overlap.height) > threshold
                }
            } ?? []
        }

        public func combinedZonesRect(_ indices: some Sequence<Int>) -> CGRect? { indices.lazy.compactMap(rect(at:)).union }

        public static func combinedZonesRect(across selections: [(zones: Self, indices: [Int])]) -> CGRect? {
            selections.lazy.compactMap { selection in selection.zones.combinedZonesRect(selection.indices) }.union
        }

        private func hits(_ index: Int, at point: CGPoint, reach: Double) -> Bool {
            let rect = rects[index]
            return rect.isFiniteNonEmpty && rect.insetBy(dx: -reach, dy: -reach).contains(point)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence<CGRect> { fileprivate var union: CGRect? { reduce(nil) { (union: CGRect?, rect: CGRect) in union?.union(rect) ?? rect } } }
