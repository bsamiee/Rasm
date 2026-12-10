public import CoreGraphics
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public typealias DisplayID = UInt32
public typealias DisplayUUID = UUID
public typealias SpaceID = UInt64

public enum DisplayDirection: String, Hashable, Codable, Sendable, CaseIterable {
    // --- [CASES]

    case left
    case right
    case up
    case down

    // --- [GEOMETRY]

    public var opposite: Self {
        switch self {
            case .left: .right
            case .right: .left
            case .up: .down
            case .down: .up
        }
    }

    public var edge: CGRectEdge {
        switch self {
            case .left: .minXEdge
            case .right: .maxXEdge
            case .up: .minYEdge
            case .down: .maxYEdge
        }
    }
}

public enum LayoutEdge: String, Hashable, Codable, Sendable, CaseIterable {
    case minX
    case maxX
    case minY
    case maxY

    public init(_ edge: CGRectEdge) {
        self =
            switch edge {
                case .minXEdge: .minX
                case .maxXEdge: .maxX
                case .minYEdge: .minY
                case .maxYEdge: .maxY
            }
    }

    public var rectEdge: CGRectEdge {
        switch self {
            case .minX: .minXEdge
            case .maxX: .maxXEdge
            case .minY: .minYEdge
            case .maxY: .maxYEdge
        }
    }

    public var opposite: Self {
        switch self {
            case .minX: .maxX
            case .maxX: .minX
            case .minY: .maxY
            case .maxY: .minY
        }
    }

    public var axis: LayoutAxis {
        switch self {
            case .minX, .maxX: .horizontal
            case .minY, .maxY: .vertical
        }
    }

    public var direction: DisplayDirection {
        switch self {
            case .minX: .left
            case .maxX: .right
            case .minY: .up
            case .maxY: .down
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

public struct BezelRadii: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let topLeading: Double
    public let topTrailing: Double
    public let bottomLeading: Double
    public let bottomTrailing: Double

    // --- [CONSTANTS]

    public static let zero = Self(topLeading: 0, topTrailing: 0, bottomLeading: 0, bottomTrailing: 0)

    // --- [INITIALIZATION]

    public init(topLeading: Double, topTrailing: Double, bottomLeading: Double, bottomTrailing: Double) {
        self.topLeading = topLeading
        self.topTrailing = topTrailing
        self.bottomLeading = bottomLeading
        self.bottomTrailing = bottomTrailing
    }

    public static func uniform(_ radius: Double) -> Self {
        Self(topLeading: radius, topTrailing: radius, bottomLeading: radius, bottomTrailing: radius)
    }
}

public struct PaddingInsets: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let top: Double
    public let bottom: Double
    public let left: Double
    public let right: Double

    // --- [CONSTANTS]

    public static let zero = Self(top: 0, bottom: 0, left: 0, right: 0)

    // --- [INITIALIZATION]

    public init(top: Double, bottom: Double, left: Double, right: Double) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    public static func uniform(_ inset: Double) -> Self {
        Self(top: inset, bottom: inset, left: inset, right: inset)
    }

    func insetting(_ rect: CGRect, minimumSize: CGSize = .zero) -> CGRect {
        CGRect(
            x: rect.minX + left,
            y: rect.minY + top,
            width: max(minimumSize.width, rect.width - left - right),
            height: max(minimumSize.height, rect.height - top - bottom),
        )
    }
}

public struct PaddingPolicy: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let outer: PaddingInsets
    public let externalBar: Double
    public let windowGap: Double
    public let ignoreNotch: Bool
    public let minimumDiagonalInches: Double
    public let stageManagerStrip: ClosedRange<Double>
    public let skipInnerGapForCentering: Bool

    // --- [CONSTANTS]

    public static let standard = Self()

    // --- [INITIALIZATION]

    public init(
        outer: PaddingInsets = .zero,
        externalBar: Double = 0,
        windowGap: Double = 0,
        ignoreNotch: Bool = false,
        minimumDiagonalInches: Double = 0,
        stageManagerStrip: ClosedRange<Double> = 50...250,
        skipInnerGapForCentering: Bool = true,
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

public struct DisplayFrame: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let id: DisplayID
    public let uuid: DisplayUUID
    public let bounds: CGRect
    public let usableBounds: CGRect
    public let diagonalInches: Double
    public let bezelRadii: BezelRadii
    public let scale: Double
    public let isMain: Bool
    public let isBuiltIn: Bool
    public let isAsleep: Bool
    public let isOnline: Bool
    public let rotation: Double

    // --- [INITIALIZATION]

    public init(
        id: DisplayID,
        bounds: CGRect,
        uuid: DisplayUUID = DisplayUUID(),
        usableBounds: CGRect? = nil,
        diagonalInches: Double = 0,
        bezelRadii: BezelRadii = .zero,
        scale: Double = 1,
        isMain: Bool = false,
        isBuiltIn: Bool = false,
        isAsleep: Bool = false,
        isOnline: Bool = true,
        rotation: Double = 0,
    ) {
        self.id = id
        self.uuid = uuid
        self.bounds = bounds
        self.usableBounds = usableBounds ?? bounds
        self.diagonalInches = diagonalInches
        self.bezelRadii = bezelRadii
        self.scale = scale
        self.isMain = isMain
        self.isBuiltIn = isBuiltIn
        self.isAsleep = isAsleep
        self.isOnline = isOnline
        self.rotation = rotation
    }

    // --- [QUERIES]

    public var isUsable: Bool {
        !isAsleep && isOnline && Self.isUsableRect(bounds)
    }

    public var center: CGPoint {
        CGPoint(x: bounds.midX, y: bounds.midY)
    }

    public func paddedBounds(
        using policy: PaddingPolicy,
        stageManagerStripWidth: Double? = nil,
        stageManagerEdge: LayoutEdge = .minX,
    ) -> CGRect {
        let base = policy.ignoreNotch ? bounds : usableBounds
        guard diagonalInches >= policy.minimumDiagonalInches else { return base }
        let stripInset = stageManagerStripWidth.map { width in min(max(width, policy.stageManagerStrip.lowerBound), policy.stageManagerStrip.upperBound) } ?? 0
        return PaddingInsets(
            top: policy.outer.top + policy.externalBar + (stageManagerEdge == .minY ? stripInset : 0),
            bottom: policy.outer.bottom + (stageManagerEdge == .maxY ? stripInset : 0),
            left: policy.outer.left + (stageManagerEdge == .minX ? stripInset : 0),
            right: policy.outer.right + (stageManagerEdge == .maxX ? stripInset : 0),
        ).insetting(base)
    }
}

public struct DisplayPerimeter<Item: Sendable, ID: Comparable & Sendable>: Sendable {
    public let item: Item
    public let id: ID
    public let bounds: CGRect

    public init(item: Item, id: ID, bounds: CGRect) {
        self.item = item
        self.id = id
        self.bounds = bounds
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DisplayFrame {
    public static func clockwise<Item: Sendable, ID: Comparable & Hashable & Sendable>(
        _ items: [Item],
        id: KeyPath<Item, ID>,
        bounds: (Item) -> CGRect,
    ) -> [Item] {
        let entries = items.map { item in DisplayPerimeter(item: item, id: item[keyPath: id], bounds: bounds(item)) }
        let shells = sequence(state: entries) { remaining -> [DisplayPerimeter<Item, ID>]? in
            guard !remaining.isEmpty else { return nil }
            let shell = perimeter(remaining)
            let consumed = Set(shell.map(\.id))
            remaining.removeAll { entry in consumed.contains(entry.id) }
            return shell
        }
        return shells.flatMap { shell in shell.map(\.item) }
    }

    public static func zOrdered(_ displays: [Self]) -> [Self] {
        let fromTop = displays.sorted { lhs, rhs in
            (lhs.bounds.minY, lhs.bounds.minX, lhs.id) < (rhs.bounds.minY, rhs.bounds.minX, rhs.id)
        }
        let rows = sequence(state: fromTop[...]) { pending -> [Self]? in
            guard let leader = pending.first else { return nil }
            let row = sequence(state: (pending: pending.dropFirst(), bottom: leader.bounds.maxY)) { state -> Self? in
                guard let next = state.pending.first, next.bounds.minY < state.bottom else { return nil }
                state.pending = state.pending.dropFirst()
                state.bottom = min(state.bottom, next.bounds.maxY)
                return next
            }
            let ordered = ([leader] + Array(row)).sorted { lhs, rhs in
                (lhs.bounds.minX, lhs.bounds.minY, lhs.id) < (rhs.bounds.minX, rhs.bounds.minY, rhs.id)
            }
            pending = pending.dropFirst(ordered.count)
            return ordered
        }
        return Array(rows.joined())
    }

    public static func directionalTarget(
        from originID: DisplayID,
        direction: DisplayDirection,
        in displays: [Self],
        wrap: Bool = true,
        spanOverlapRatio: Double = 0.1,
    ) -> Self? {
        let usable = displays.filter(\.isUsable)
        guard let origin = usable.first(where: { display in display.id == originID }) else { return nil }
        let others = usable.filter { display in display.id != originID }
        guard !others.isEmpty else { return nil }
        let directional = others.filter { candidate in
            isInDirection(candidate.bounds, of: origin.bounds, direction: direction, spanOverlapRatio: spanOverlapRatio)
        }
        let forward = nearest(
            to: origin.bounds,
            in: directional.isEmpty ? centerCandidates(others, of: origin.bounds, direction: direction) : directional,
        )
        return forward ?? (wrap ? farthestOpposite(in: others, direction: direction) : nil)
    }

    public static func stackTarget(for frame: CGRect, in displays: [Self], minimumOverlapFraction: Double = 0.5) -> Self? {
        let usable = zOrdered(displays.filter(\.isUsable))
        let frameArea = Double(frame.width * frame.height)
        guard frameArea > 0 else { return greatestOverlap(for: frame, in: usable) }
        let scored = usable.compactMap { display -> (display: Self, area: Double)? in
            let overlap = frame.intersection(display.bounds)
            let area = overlap.isNull ? 0 : Double(overlap.width * overlap.height)
            return area / frameArea > minimumOverlapFraction ? (display, area) : nil
        }
        return scored.max { lhs, rhs in
            (lhs.area, lhs.display.isMain ? 1 : 0) < (rhs.area, rhs.display.isMain ? 1 : 0)
        }?.display ?? usable.first(where: \.isMain) ?? usable.first
    }

    public static func greatestOverlap(for frame: CGRect, in displays: [Self]) -> Self? {
        displays
            .filter(\.isUsable)
            .compactMap { display -> (display: Self, area: Double)? in
                let overlap = frame.intersection(display.bounds)
                return overlap.isNull ? nil : (display, Double(overlap.width * overlap.height))
            }
            .max { lhs, rhs in lhs.area < rhs.area }?.display
    }

    public static func classifyOverlap(frame: CGRect, with bounds: CGRect) -> DisplayOverlap {
        let intersection = frame.intersection(bounds)
        return switch (bounds.contains(frame), frame.contains(bounds), intersection.isNull || intersection.isEmpty) {
            case (true, _, _): .inside
            case (false, true, _): .contains
            case (false, false, true): .disjoint
            case (false, false, false): .partial(area: Double(intersection.width * intersection.height))
        }
    }

    public static func outerEdgeDisplay(
        for edge: CGRectEdge,
        in displays: [Self],
        overlapThreshold: Double = 100,
    ) -> Self? {
        outerEdgeDisplay(for: edge, from: nil, in: displays, overlapThreshold: overlapThreshold)
    }

    public static func outerEdgeDisplay(
        for edge: CGRectEdge,
        from originID: DisplayID?,
        in displays: [Self],
        overlapThreshold: Double = 100,
    ) -> Self? {
        let usable = displays.filter(\.isUsable)
        let direction = LayoutEdge(edge).direction
        func outward(from candidate: Self) -> Self? {
            let aligned = usable.filter { other in
                let overlap =
                    switch direction {
                        case .left, .right: orthogonalOverlap(candidate.bounds.minY...candidate.bounds.maxY, other.bounds.minY...other.bounds.maxY)
                        case .up, .down: orthogonalOverlap(candidate.bounds.minX...candidate.bounds.maxX, other.bounds.minX...other.bounds.maxX)
                    }
                return other.id != candidate.id && overlap >= overlapThreshold
                    && isInDirection(other.bounds, of: candidate.bounds, direction: direction, spanOverlapRatio: 0)
            }
            return nearest(to: candidate.bounds, in: aligned)
        }
        switch originID {
            case let id?:
                guard let origin = usable.first(where: { display in display.id == id }) else { return nil }
                return sequence(first: origin, next: outward).reduce(origin) { _, display in display }
            case nil:
                return zOrdered(usable).first { outward(from: $0) == nil }
        }
    }

    public static func normalizedRect(_ rect: CGRect, within bounds: CGRect) -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        return CGRect(
            x: (rect.minX - bounds.minX) / bounds.width,
            y: (rect.minY - bounds.minY) / bounds.height,
            width: rect.width / bounds.width,
            height: rect.height / bounds.height,
        )
    }

    public static func denormalizedRect(_ normalized: CGRect, within bounds: CGRect) -> CGRect {
        CGRect(
            x: bounds.minX + normalized.minX * bounds.width,
            y: bounds.minY + normalized.minY * bounds.height,
            width: normalized.width * bounds.width,
            height: normalized.height * bounds.height,
        )
    }

    public static func isUsableRect(_ rect: CGRect) -> Bool {
        rect.minX.isFinite && rect.minY.isFinite && rect.width.isFinite && rect.height.isFinite && rect.width > 0 && rect.height > 0
    }

    public static func clampedRect(_ rect: CGRect, to bounds: CGRect, minSize: CGSize = .zero) -> CGRect {
        let width = min(bounds.width, max(minSize.width, rect.width))
        let height = min(bounds.height, max(minSize.height, rect.height))
        let x = min(max(rect.minX, bounds.minX), bounds.maxX - width)
        let y = min(max(rect.minY, bounds.minY), bounds.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    // --- [PERIMETER_AND_TARGETING]

    static func cumulativeOffsets(for spans: [Double], start: Double = 0, gap: Double = 0) -> [Double] {
        guard !spans.isEmpty else { return [] }
        return Array(
            sequence(state: (index: 0, cursor: start)) { state in
                guard state.index < spans.count else { return nil }
                let current = state.cursor
                state.cursor += spans[state.index] + gap
                state.index += 1
                return current
            }
        )
    }

    private static func perimeter<Item: Sendable, ID: Comparable & Hashable & Sendable>(
        _ remaining: [DisplayPerimeter<Item, ID>]
    ) -> [DisplayPerimeter<Item, ID>] {
        let top =
            remaining
            .filter { entry in
                !remaining.contains { other in
                    other.id != entry.id && other.bounds.maxY <= entry.bounds.minY && intervalsOverlap(other.bounds.minX, other.bounds.maxX, entry.bounds.minX, entry.bounds.maxX)
                }
            }
            .sorted { lhs, rhs in (lhs.bounds.minX, lhs.bounds.minY, lhs.id) < (rhs.bounds.minX, rhs.bounds.minY, rhs.id) }
        let right =
            remaining
            .filter { entry in
                !remaining.contains { other in
                    other.id != entry.id && other.bounds.minX >= entry.bounds.maxX && intervalsOverlap(other.bounds.minY, other.bounds.maxY, entry.bounds.minY, entry.bounds.maxY)
                }
            }
            .sorted { lhs, rhs in (lhs.bounds.minY, -lhs.bounds.maxX, lhs.id) < (rhs.bounds.minY, -rhs.bounds.maxX, rhs.id) }
        let bottom =
            remaining
            .filter { entry in
                !remaining.contains { other in
                    other.id != entry.id && other.bounds.minY >= entry.bounds.maxY && intervalsOverlap(other.bounds.minX, other.bounds.maxX, entry.bounds.minX, entry.bounds.maxX)
                }
            }
            .sorted { lhs, rhs in (-lhs.bounds.maxX, -lhs.bounds.maxY, lhs.id) < (-rhs.bounds.maxX, -rhs.bounds.maxY, rhs.id) }
        let left =
            remaining
            .filter { entry in
                !remaining.contains { other in
                    other.id != entry.id && other.bounds.maxX <= entry.bounds.minX && intervalsOverlap(other.bounds.minY, other.bounds.maxY, entry.bounds.minY, entry.bounds.maxY)
                }
            }
            .sorted { lhs, rhs in (-lhs.bounds.maxY, lhs.bounds.minX, lhs.id) < (-rhs.bounds.maxY, rhs.bounds.minX, rhs.id) }
        return (top + right + bottom + left).uniqued(by: \.id)
    }

    private static func intervalsOverlap(_ aMin: Double, _ aMax: Double, _ bMin: Double, _ bMax: Double) -> Bool {
        min(aMax, bMax) - max(aMin, bMin) > 0
    }

    private static func orthogonalOverlap(_ lhs: ClosedRange<Double>, _ rhs: ClosedRange<Double>) -> Double {
        max(0, min(lhs.upperBound, rhs.upperBound) - max(lhs.lowerBound, rhs.lowerBound))
    }

    private static func isInDirection(
        _ candidate: CGRect,
        of origin: CGRect,
        direction: DisplayDirection,
        spanOverlapRatio: Double,
    ) -> Bool {
        let verticalOverlap = orthogonalOverlap(candidate.minY...candidate.maxY, origin.minY...origin.maxY)
        let horizontalOverlap = orthogonalOverlap(candidate.minX...candidate.maxX, origin.minX...origin.maxX)
        return switch direction {
            case .left:
                candidate.midX < origin.minX && verticalOverlap >= min(origin.height, candidate.height) * spanOverlapRatio
            case .right:
                candidate.midX > origin.maxX && verticalOverlap >= min(origin.height, candidate.height) * spanOverlapRatio
            case .up:
                candidate.midY < origin.minY && horizontalOverlap >= min(origin.width, candidate.width) * spanOverlapRatio
            case .down:
                candidate.midY > origin.maxY && horizontalOverlap >= min(origin.width, candidate.width) * spanOverlapRatio
        }
    }

    private static func centerCandidates(_ displays: [Self], of origin: CGRect, direction: DisplayDirection) -> [Self] {
        displays.filter { candidate in
            switch direction {
                case .left: candidate.bounds.midX < origin.midX
                case .right: candidate.bounds.midX > origin.midX
                case .up: candidate.bounds.midY < origin.midY
                case .down: candidate.bounds.midY > origin.midY
            }
        }
    }

    private static func nearest(to origin: CGRect, in displays: [Self]) -> Self? {
        displays.min { lhs, rhs in
            hypot(lhs.bounds.midX - origin.midX, lhs.bounds.midY - origin.midY)
                < hypot(rhs.bounds.midX - origin.midX, rhs.bounds.midY - origin.midY)
        }
    }

    private static func farthestOpposite(in displays: [Self], direction: DisplayDirection) -> Self? {
        displays.max { lhs, rhs in
            switch direction {
                case .left: lhs.bounds.midX < rhs.bounds.midX
                case .right: lhs.bounds.midX > rhs.bounds.midX
                case .up: lhs.bounds.midY < rhs.bounds.midY
                case .down: lhs.bounds.midY > rhs.bounds.midY
            }
        }
    }
}

extension Sequence {
    func uniqued<Key: Hashable>(by key: (Element) -> Key) -> [Element] {
        var seen = Set<Key>()
        return filter { element in seen.insert(key(element)).inserted }
    }
}
