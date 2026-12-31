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
        let transform = CGAffineTransform(translationX: bounds.minX, y: bounds.minY).scaledBy(x: bounds.width / referenceSize.width, y: bounds.height / referenceSize.height)
        return referenceSize.isPositiveFinite
            ? zones.map { zone in
                let scaled = zone.applying(transform)
                return scaled.insetBy(dx: min(scaled.width, gap) / 2, dy: min(scaled.height, gap) / 2)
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
        let step = min(max(0, offset), (bounds.width - size.width - inset.width) / steps, (bounds.height - size.height - inset.height) / steps)
        return (0..<max(0, count)).map { index in
            CGRect(x: bounds.minX + inset.width, y: bounds.minY + inset.height, width: size.width, height: size.height).offsetBy(dx: Double(index) * step, dy: Double(index) * step)
        }
    }

    private static func divisions(_ count: Int, in bounds: CGRect, gap: Double) -> [CGRect] {
        let gap = min(gap, bounds.width / Double(count + 1), bounds.height / 2)
        let width = max(0, bounds.width - gap * Double(count + 1)) / Double(count)
        return (0..<count).map { index in CGRect(x: bounds.minX + (gap + Double(index) * (width + gap)), y: bounds.minY + gap, width: width, height: max(0, bounds.height - gap * 2)) }
    }
}

public struct ZoneLayout: Hashable, Codable, Sendable {
    package static let quickHotkeys = 0...9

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

        public func zones(at point: CGPoint, sensitivityRadius radius: Double? = nil) -> [Int] {
            let reach = max(0, radius ?? layout.sensitivityRadius)
            return rects.indices.filter { index in point.isFinite && rect(at: index)?.insetBy(dx: -reach, dy: -reach).contains(point) == true }
        }

        public func selectZone(at point: CGPoint, cursorCycle: Int = 0, tieTolerance: CGFloat = 0.5) -> Int? {
            let hits = zones(at: point)
            func least(_ score: (CGRect) -> CGFloat) -> Int? {
                let scores = hits.map { index in (index: index, score: score(rects[index])) }
                return scores.lazy.map(\.score).min().flatMap { best in scores.first { hit in hit.score - best <= max(0, tieTolerance) }?.index }
            }
            return switch layout.overlappingAlgorithm {
            case .smallest: least { rect in rect.width * rect.height }
            case .largest: least { rect in -rect.width * rect.height }
            case .positional: hits.isEmpty ? nil : hits[Int(cursorCycle.magnitude % UInt(hits.count))]
            case .closestCenter: least { rect in hypot(rect.midX - point.x, rect.midY - point.y) }
            }
        }

        public func combinedZoneRange(from start: Int, to end: Int, minimumOverlap: CGFloat = 1) -> [Int] {
            let span = rect(at: start).flatMap { first in rect(at: end).map(first.union) } ?? .null
            return rects.indices.filter { index in
                let overlap = rect(at: index)?.intersection(span) ?? .null
                return min(overlap.width, overlap.height) > max(0, minimumOverlap)
            }
        }

        public func combinedZonesRect(_ indices: some Sequence<Int>) -> CGRect? { indices.lazy.compactMap(rect(at:)).union }

        public static func combinedZonesRect(across selections: [(zones: Self, indices: [Int])]) -> CGRect? {
            selections.lazy.compactMap { selection in selection.zones.combinedZonesRect(selection.indices) }.union
        }

        package func rect(at index: Int) -> CGRect? { rects.element(at: index).flatMap { rect in rect.isFiniteNonEmpty ? rect : nil } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence<CGRect> { fileprivate var union: CGRect? { reduce(nil) { (union: CGRect?, rect: CGRect) in union?.union(rect) ?? rect } } }
