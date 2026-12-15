internal import Algorithms
public import CoreGraphics
internal import Encoding
public import Foundation
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum DisplayDirection: String, Hashable, Codable, Sendable, CaseIterable {
    // --- [CASES]

    case left
    case right
    case up
    case down

    // --- [GEOMETRY]

    public var step: (dx: Int, dy: Int) { traits.step }

    public var opposite: Self { traits.opposite }

    public var axis: LayoutAxis { step.dx == 0 ? .vertical : .horizontal }

    public var rectEdge: CGRectEdge { traits.rectEdge }

    var outward: CGAffineTransform { CGAffineTransform(a: CGFloat(step.dx), b: CGFloat(abs(step.dy)), c: CGFloat(step.dy), d: CGFloat(abs(step.dx)), tx: 0, ty: 0) }

    private var traits: (step: (dx: Int, dy: Int), opposite: Self, rectEdge: CGRectEdge) {
        switch self {
        case .left: ((-1, 0), .right, .minXEdge)
        case .right: ((1, 0), .left, .maxXEdge)
        case .up: ((0, -1), .down, .minYEdge)
        case .down: ((0, 1), .up, .maxYEdge)
        }
    }
}

@TaggedCodable public enum DisplaySelector: Hashable, Sendable {
    case next
    case previous
    case direction(direction: DisplayDirection)
    case index(slot: Int)

    public enum Order: String, Codable, Sendable {
        case rows
        case clockwise
    }

    public func destination(from origin: DisplayFrame.ID, in displays: [DisplayFrame], order: Order = .clockwise, wraps: Bool = true) -> DisplayFrame? {
        let usable = displays.filter(\.isUsable)
        switch self {
        case .direction(let direction): return DisplayFrame.directionalTarget(from: origin, direction: direction, in: usable, wrap: wraps)
        case .index(let slot): return slot > 0 && slot <= usable.count ? DisplayFrame.zOrdered(usable, bounds: \.bounds)[slot - 1] : nil
        case .next, .previous:
            let ordered = order == .clockwise && usable.count > 2 ? DisplayFrame.clockwise(usable, bounds: \.bounds) : DisplayFrame.zOrdered(usable, bounds: \.bounds)
            return ordered.firstIndex { display in display.id == origin }.flatMap { index in
                let next = index + (self == .next ? 1 : -1)
                return ordered.indices.contains(next) ? ordered[next] : wraps ? (self == .next ? ordered.first : ordered.last) : nil
            }
        }
    }
}

public enum DisplayOverlap: Equatable, Sendable {
    case inside
    case contains
    case partial(area: Double)
    case disjoint
}

// --- [MODELS] --------------------------------------------------------------------------

public struct PaddingInsets: Hashable, Codable, Sendable {
    public let top: Double
    public let bottom: Double
    public let left: Double
    public let right: Double

    public static let zero = uniform(0)

    public init(top: Double, bottom: Double, left: Double, right: Double) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    public static func uniform(_ inset: Double) -> Self { Self(top: inset, bottom: inset, left: inset, right: inset) }

    func insetting(_ rect: CGRect, minimumSize: CGSize = .zero) -> CGRect {
        CGRect(x: rect.minX + left, y: rect.minY + top, width: max(minimumSize.width, rect.width - left - right), height: max(minimumSize.height, rect.height - top - bottom))
    }
}

public struct PaddingPolicy: Hashable, Codable, Sendable {
    public let outer: PaddingInsets
    public let externalBar: Double
    public let windowGap: Double
    public let ignoreNotch: Bool
    public let minimumDiagonalInches: Double
    public let stageManagerStrip: ClosedRange<Double>
    public let skipInnerGapForCentering: Bool

    public static let standard = Self()

    public init(
        outer: PaddingInsets = .zero, externalBar: Double = 0, windowGap: Double = 0, ignoreNotch: Bool = false, minimumDiagonalInches: Double = 0, stageManagerStrip: ClosedRange<Double> = 50...250,
        skipInnerGapForCentering: Bool = true
    ) {
        self.outer = outer
        self.externalBar = externalBar
        self.windowGap = windowGap
        self.ignoreNotch = ignoreNotch
        self.minimumDiagonalInches = minimumDiagonalInches
        self.stageManagerStrip = stageManagerStrip
        self.skipInnerGapForCentering = skipInnerGapForCentering
    }
}

public struct BezelRadii: Hashable, Codable, Sendable {
    public let topLeading: Double
    public let topTrailing: Double
    public let bottomLeading: Double
    public let bottomTrailing: Double

    public static let zero = uniform(0)
    public static let standardWindowCorner = 16.0

    public init(topLeading: Double, topTrailing: Double, bottomLeading: Double, bottomTrailing: Double) {
        (self.topLeading, self.topTrailing, self.bottomLeading, self.bottomTrailing) = (topLeading, topTrailing, bottomLeading, bottomTrailing)
    }

    public static func uniform(_ radius: Double) -> Self { Self(topLeading: radius, topTrailing: radius, bottomLeading: radius, bottomTrailing: radius) }
}

public struct DisplayFrame: Identifiable, Hashable, Codable, Sendable {
    public let id: Tagged<Self, UInt32>
    public let uuid: UUID
    public let bounds: CGRect
    public let usableBounds: CGRect
    public let diagonalInches: Double
    private let bezel: BezelRadii?
    public let scale: Double
    public let isMain: Bool
    public let isBuiltIn: Bool
    public let isAsleep: Bool
    public let isOnline: Bool
    public let rotation: Double

    public init(
        id: ID, bounds: CGRect, uuid: UUID? = nil, usableBounds: CGRect? = nil, diagonalInches: Double = 0, bezelRadii: BezelRadii? = nil, scale: Double = 1, isMain: Bool = false,
        isBuiltIn: Bool = false, isAsleep: Bool = false, isOnline: Bool = true, rotation: Double = 0
    ) {
        let raw = id.rawValue
        self.id = id
        self.uuid = uuid ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(raw >> 24), UInt8(raw >> 16 & 0xFF), UInt8(raw >> 8 & 0xFF), UInt8(raw & 0xFF)))
        self.bounds = bounds
        self.usableBounds = usableBounds ?? bounds
        self.diagonalInches = diagonalInches
        self.bezel = bezelRadii
        self.scale = scale
        self.isMain = isMain
        self.isBuiltIn = isBuiltIn
        self.isAsleep = isAsleep
        self.isOnline = isOnline
        self.rotation = rotation
    }

    public var isUsable: Bool { !isAsleep && isOnline && bounds.isFiniteNonEmpty }

    public var bezelRadii: BezelRadii { bezel ?? .zero }

    public var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }

    private enum CodingKeys: String, CodingKey {
        case id
        case uuid
        case bounds
        case usableBounds
        case diagonalInches
        case bezel = "bezelRadii"
        case scale
        case isMain
        case isBuiltIn
        case isAsleep
        case isOnline
        case rotation
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DisplayFrame {
    // --- [ORDERING]

    public static func clockwise<Item: Identifiable>(_ items: [Item], bounds: (Item) -> CGRect) -> [Item] where Item.ID: Comparable {
        let sides: [(side: DisplayDirection, walk: DisplayDirection)] = [(.up, .right), (.right, .down), (.down, .left), (.left, .up)]
        let shells = sequence(state: items.map { item in (item: item, bounds: bounds(item)) }) { remaining -> [(item: Item, bounds: CGRect)]? in
            let shell: [(item: Item, bounds: CGRect)] = sides.flatMap { side, walk in
                remaining.filter { entry in
                    !remaining.contains { other in
                        other.item.id != entry.item.id && other.bounds.facing(side).minX >= entry.bounds.facing(side).maxX && other.bounds.overlap(entry.bounds, across: side).shared > 0
                    }
                }.sorted { lhs, rhs in
                    (lhs.bounds.facing(walk).minX, lhs.bounds.facing(side.opposite).minX, lhs.item.id) < (rhs.bounds.facing(walk).minX, rhs.bounds.facing(side.opposite).minX, rhs.item.id)
                }
            }.uniqued { entry in entry.item.id }
            remaining.removeAll { entry in shell.contains { held in held.item.id == entry.item.id } }
            return shell.isEmpty ? nil : shell
        }
        return shells.joined().map(\.item)
    }

    public static func zOrdered<Item: Identifiable>(_ items: [Item], bounds: (Item) -> CGRect) -> [Item] where Item.ID: Comparable {
        let fromTop = items.map { item in (item: item, bounds: bounds(item)) }.sorted { lhs, rhs in (lhs.bounds.minY, lhs.bounds.minX, lhs.item.id) < (rhs.bounds.minY, rhs.bounds.minX, rhs.item.id) }
        let rows = fromTop.dropFirst().reductions((row: 0, bottom: fromTop.first?.bounds.maxY ?? 0)) {
            (row: (row: Int, bottom: CGFloat), next: (item: Item, bounds: CGRect)) -> (row: Int, bottom: CGFloat) in
            next.bounds.minY < row.bottom ? (row.row, min(row.bottom, next.bounds.maxY)) : (row.row + 1, next.bounds.maxY)
        }
        return zip(rows, fromTop).sorted { lhs, rhs in (lhs.0.row, lhs.1.bounds.minX, lhs.1.bounds.minY, lhs.1.item.id) < (rhs.0.row, rhs.1.bounds.minX, rhs.1.bounds.minY, rhs.1.item.id) }.map(
            \.1.item)
    }

    // --- [TARGETING]

    public static func containing(_ point: CGPoint, in displays: some Sequence<Self>, previous: ID? = nil, velocity: CGVector = .zero) -> Self? {
        let dx = velocity.dx.isFinite ? velocity.dx : 0
        let dy = velocity.dy.isFinite ? velocity.dy : 0
        func preference(_ display: Self) -> (Int, Int, CGFloat, Int, Int, UInt32) {
            let bounds = display.bounds
            let onVerticalEdge = point.x == bounds.minX || point.x == bounds.maxX
            let onHorizontalEdge = point.y == bounds.minY || point.y == bounds.maxY
            let departureX = onVerticalEdge ? (point.x == bounds.maxX ? dx : -dx) : 0
            let departureY = onHorizontalEdge ? (point.y == bounds.maxY ? dy : -dy) : 0
            return (
                onVerticalEdge || onHorizontalEdge ? 0 : 1, display.id == previous ? 1 : 0, departureX + departureY, bounds.contains(point) ? 1 : 0, display.isMain ? 1 : 0,
                UInt32.max - display.id.rawValue
            )
        }
        return displays.lazy.filter { display in
            let bounds = display.bounds
            return display.isUsable && point.x >= bounds.minX && point.x <= bounds.maxX && point.y >= bounds.minY && point.y <= bounds.maxY
        }.max { first, second in preference(first) < preference(second) }
    }

    public static func directionalTarget(from originID: ID, direction: DisplayDirection, in displays: [Self], wrap: Bool = true, spanOverlapRatio: Double = 0.1) -> Self? {
        let usable = displays.filter(\.isUsable)
        return usable.first { display in display.id == originID }.flatMap { (origin: Self) -> Self? in
            let others = usable.filter { display in display.id != originID }
            let source = origin.bounds.facing(direction)
            let ahead = others.filter { display in display.bounds.facing(direction).midX > source.midX }
            func aligned(_ display: Self) -> Bool {
                let overlap = display.bounds.overlap(origin.bounds, across: direction)
                return overlap.shared >= overlap.shorter * spanOverlapRatio
            }
            func wrappedRank(_ display: Self) -> (Int, CGFloat, CGFloat, ID) {
                let frame = display.bounds.facing(direction)
                return (aligned(display) ? 0 : 1, frame.midX, abs(frame.midY - source.midY), display.id)
            }
            let direct = ahead.filter { display in display.bounds.facing(direction).midX > source.maxX && aligned(display) }
            return nearest(to: origin.bounds, in: direct) ?? nearest(to: origin.bounds, in: ahead) ?? (wrap ? others.min { lhs, rhs in wrappedRank(lhs) < wrappedRank(rhs) } : nil)
        }
    }

    public static func outerEdgeDisplay(for edge: DisplayDirection, in displays: [Self], from originID: ID? = nil, overlapThreshold: Double? = nil) -> Self? {
        let usable = displays.filter(\.isUsable)
        let outward = { (display: Self) -> Self? in
            nearest(
                to: display.bounds,
                in: usable.filter { other in
                    let overlap = other.bounds.overlap(display.bounds, across: edge)
                    return other.bounds.facing(edge).midX > display.bounds.facing(edge).maxX && max(0, overlap.shared) >= (overlapThreshold ?? min(100, overlap.shorter / 2))
                })
        }
        return switch originID {
        case let id?: usable.first { display in display.id == id }.map { origin in sequence(first: origin, next: outward).reduce(origin) { _, next in next } }
        case nil: zOrdered(usable, bounds: \.bounds).first { display in outward(display) == nil }
        }
    }

    public static func stackTarget(for frame: CGRect, in displays: [Self], minimumOverlapFraction: Double = 0.5) -> Self? {
        let usable = zOrdered(displays.filter(\.isUsable), bounds: \.bounds)
        let held: [(display: Self, area: Double)] = usable.compactMap { display in frame.overlapArea(with: display.bounds).map { area in (display: display, area: area) } }
        let frameArea = Double(frame.width * frame.height)
        let majority = held.filter { entry in entry.area > frameArea * minimumOverlapFraction }.max { lhs, rhs in (lhs.area, lhs.display.isMain ? 1 : 0) < (rhs.area, rhs.display.isMain ? 1 : 0) }
        return frameArea > 0 ? majority?.display ?? usable.first(where: \.isMain) ?? usable.first : greatestOverlap(for: frame, in: usable)
    }

    public static func greatestOverlap(for frame: CGRect, in displays: [Self], preferring preferred: ID? = nil) -> Self? {
        let held: [(display: Self, area: Double)] = (frame.isFiniteNonEmpty ? displays : []).filter(\.isUsable).compactMap { display in
            frame.overlapArea(with: display.bounds).flatMap { area in area > 0 ? (display: display, area: area) : nil }
        }
        let rank = { (display: Self, area: Double) in (area, display.id == preferred ? 1 : 0, display.isMain ? 1 : 0, UInt32.max - display.id.rawValue) }
        return held.max { lhs, rhs in rank(lhs.display, lhs.area) < rank(rhs.display, rhs.area) }?.display
    }

    private static func nearest(to origin: CGRect, in displays: [Self]) -> Self? {
        let rank = { (display: Self) in (hypot(display.bounds.midX - origin.midX, display.bounds.midY - origin.midY), display.id) }
        return displays.min { lhs, rhs in rank(lhs) < rank(rhs) }
    }

    // --- [GEOMETRY]

    public func paddedBounds(using policy: PaddingPolicy, stageManager: (edge: DisplayDirection, width: Double)? = nil) -> CGRect {
        let base = policy.ignoreNotch ? bounds : usableBounds
        let strip = { (side: DisplayDirection) -> Double in
            stageManager.map { manager in manager.edge == side ? min(max(manager.width, policy.stageManagerStrip.lowerBound), policy.stageManagerStrip.upperBound) : 0 } ?? 0
        }
        return diagonalInches >= policy.minimumDiagonalInches
            ? PaddingInsets(
                top: policy.outer.top + policy.externalBar + strip(.up), bottom: policy.outer.bottom + strip(.down), left: policy.outer.left + strip(.left), right: policy.outer.right + strip(.right)
            ).insetting(base) : base
    }

    public static func classifyOverlap(frame: CGRect, with bounds: CGRect) -> DisplayOverlap {
        switch (bounds.contains(frame), frame.contains(bounds), frame.overlapArea(with: bounds) ?? 0) {
        case (true, _, _): .inside
        case (false, true, _): .contains
        case (false, false, let area) where area > 0: .partial(area: area)
        case (false, false, _): .disjoint
        }
    }

    public static func normalizedRect(_ rect: CGRect, within bounds: CGRect) -> CGRect {
        bounds.width > 0 && bounds.height > 0
            ? CGRect(x: (rect.minX - bounds.minX) / bounds.width, y: (rect.minY - bounds.minY) / bounds.height, width: rect.width / bounds.width, height: rect.height / bounds.height) : .zero
    }

    public static func denormalizedRect(_ normalized: CGRect, within bounds: CGRect) -> CGRect {
        CGRect(x: bounds.minX + normalized.minX * bounds.width, y: bounds.minY + normalized.minY * bounds.height, width: normalized.width * bounds.width, height: normalized.height * bounds.height)
    }

    public static func clampedRect(_ rect: CGRect, to bounds: CGRect, minSize: CGSize = .zero) -> CGRect {
        let size = CGSize(width: min(bounds.width, max(minSize.width, rect.width)), height: min(bounds.height, max(minSize.height, rect.height)))
        return CGRect(x: min(max(rect.minX, bounds.minX), bounds.maxX - size.width), y: min(max(rect.minY, bounds.minY), bounds.maxY - size.height), width: size.width, height: size.height)
    }
}

extension CGRect {
    public func parked(beyond edge: DisplayDirection, of bounds: CGRect, peek: CGFloat, avoiding others: [CGRect] = []) -> CGRect {
        let place = { (side: DisplayDirection) -> CGRect in
            let (rect, limit) = (facing(side), bounds.facing(side))
            return CGRect(x: limit.maxX - peek, y: rect.minY, width: rect.width, height: rect.height).turned(side.outward.inverted())
        }
        let covered = { (rect: Self) -> Double in others.reduce(0) { area, other in area + (rect.overlapArea(with: other) ?? 0) } }
        return ([edge] + DisplayDirection.allCases).map(place).min { lhs, rhs in covered(lhs) < covered(rhs) } ?? place(edge)
    }

    func facing(_ direction: DisplayDirection) -> CGRect { turned(direction.outward) }

    fileprivate func turned(_ transform: CGAffineTransform) -> CGRect {
        let (near, far, extent) = (origin.applying(transform), CGPoint(x: maxX, y: maxY).applying(transform), size.applying(transform))
        return CGRect(x: min(near.x, far.x), y: min(near.y, far.y), width: abs(extent.width), height: abs(extent.height))
    }

    func overlap(_ other: CGRect, across direction: DisplayDirection) -> (shared: CGFloat, shorter: CGFloat) {
        let (lhs, rhs) = (facing(direction), other.facing(direction))
        return (min(lhs.maxY, rhs.maxY) - max(lhs.minY, rhs.minY), min(lhs.height, rhs.height))
    }

    fileprivate func overlapArea(with other: CGRect) -> Double? {
        let shared = intersection(other)
        return shared.isNull ? nil : Double(shared.width * shared.height)
    }
}

extension Collection<Double> {
    func stacked(from origin: Double = 0, gap: Double = 0) -> [(start: Double, length: Double)] {
        zip(reductions(origin) { start, length in start + (length + gap) }, self).map { start, length in (start: start, length: length) }
    }
}
