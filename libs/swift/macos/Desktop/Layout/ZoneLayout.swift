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

    fileprivate func order(around point: CGPoint) -> (precedes: (CGRect, CGRect) -> Bool, distance: (CGRect) -> CGFloat)? {
        let away = { (rect: CGRect) in hypot(rect.midX - point.x, rect.midY - point.y) }
        return switch self {
        case .smallest: ({ lhs, rhs in lhs.areaMagnitude < rhs.areaMagnitude }, { rect in rect.width * rect.height })
        case .largest: ({ lhs, rhs in lhs.areaMagnitude > rhs.areaMagnitude }, { rect in -rect.width * rect.height })
        case .closestCenter: ({ lhs, rhs in away(lhs) < away(rhs) }, away)
        case .positional: nil
        }
    }
}

@MemberwiseInit(.public) public struct CanvasZoneModel: Hashable, Codable, Sendable {
    public let referenceSize: CGSize
    public let zones: [CGRect]

    fileprivate func resolved(in bounds: CGRect, gap: CGSize) -> [CGRect] {
        let reference = CGRect(origin: .zero, size: referenceSize)
        return referenceSize.isPositiveFinite
            ? zones.map { zone in
                switch zone.size.isPositiveFinite ? zone.mapped(from: reference, to: bounds) : nil {
                case let scaled?: scaled.insetBy(dx: min(scaled.width, gap.width) / 2, dy: min(scaled.height, gap.height) / 2)
                case nil: .zero
                }
            } : []
    }
}

@TaggedCodable public enum ZoneLayoutKind: Hashable, Sendable {
    case blank
    case focus(count: Int, cascade: WindowArrangement.Cascade)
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

    fileprivate func resolved(in bounds: CGRect, gap: CGSize) -> [CGRect] {
        switch self {
        case .blank: []
        case .focus(let count, let cascade): cascade.placing((0..<max(0, count)).map { (id: $0, least: CGSize.zero, most: CGSize?.none) }, in: bounds).map(\.1)
        case .columns, .rows, .grid, .priorityGrid: editableGrid?.resolved(in: bounds, gap: gap) ?? []
        case .canvas(let canvas): canvas.resolved(in: bounds, gap: gap)
        }
    }
}

public struct ZoneLayout: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let name: String
    public let kind: ZoneLayoutKind
    public let sensitivityRadius: CGSize
    public let spacing: CGSize
    public internal(set) var quickHotkey: Int?
    public let overlappingAlgorithm: OverlappingZonesAlgorithm

    public init(
        name: String, kind: ZoneLayoutKind, id: UUID = UUID(), sensitivityRadius: CGSize = .zero, spacing: CGSize = .zero, quickHotkey: Int? = nil,
        overlappingAlgorithm: OverlappingZonesAlgorithm = .smallest
    ) {
        (self.id, self.name, self.kind) = (id, name, kind)
        (self.sensitivityRadius, self.spacing) = (sensitivityRadius.nonnegative, spacing.nonnegative)
        self.quickHotkey = quickHotkey
        self.overlappingAlgorithm = overlappingAlgorithm
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            name: fields.decode(forKey: .name), kind: fields.decode(forKey: .kind), id: fields.decode(forKey: .id), sensitivityRadius: fields.decode(forKey: .sensitivityRadius),
            spacing: fields.decode(forKey: .spacing), quickHotkey: fields.decode(forKey: .quickHotkey), overlappingAlgorithm: fields.decode(forKey: .overlappingAlgorithm))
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

        public func rect(at index: Int) -> CGRect? { rects.element(at: index)?.finiteNonEmpty }

        public func zones(at point: CGPoint, sensitivityRadius radius: CGSize? = nil) -> [Int] {
            let reach = radius?.nonnegative ?? layout.sensitivityRadius
            return point.isFinite ? rects.indices.filter { index in rect(at: index)?.insetBy(dx: -reach.width, dy: -reach.height).contains(point) == true } : []
        }

        public func selectZone(at point: CGPoint, cursorCycle: Int = 0, tieTolerance: CGFloat = 0.5) -> Int? {
            let hits = zones(at: point)
            return layout.overlappingAlgorithm.order(around: point).map { order in
                hits.min { lhs, rhs in order.precedes(rects[lhs], rects[rhs]) }.flatMap { best in
                    hits.first { index in !order.precedes(rects[best], rects[index]) || tieTolerance > 0 && order.distance(rects[index]) - order.distance(rects[best]) <= tieTolerance }
                }
            } ?? (hits.isEmpty ? nil : hits[Int(cursorCycle.magnitude % UInt(hits.count))])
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
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence<CGRect> { fileprivate var union: CGRect? { reduce(nil) { (union: CGRect?, rect: CGRect) in union?.union(rect) ?? rect } } }
