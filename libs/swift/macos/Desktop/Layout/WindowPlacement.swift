internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CustomPlacement: Hashable, Codable, Sendable {
    public enum Anchor: String, Hashable, Codable, Sendable, CaseIterable {
        case topLeading
        case top
        case topTrailing
        case leading
        case center
        case trailing
        case bottomLeading
        case bottom
        case bottomTrailing

        private var traits: (unit: CGPoint, opposite: Self?) {
            switch self {
            case .topLeading: (.zero, .bottomTrailing)
            case .top: (CGPoint(x: 0.5, y: 0), .bottom)
            case .topTrailing: (CGPoint(x: 1, y: 0), .bottomLeading)
            case .leading: (CGPoint(x: 0, y: 0.5), .trailing)
            case .center: (CGPoint(x: 0.5, y: 0.5), nil)
            case .trailing: (CGPoint(x: 1, y: 0.5), .leading)
            case .bottomLeading: (CGPoint(x: 0, y: 1), .topTrailing)
            case .bottom: (CGPoint(x: 0.5, y: 1), .top)
            case .bottomTrailing: (CGPoint(x: 1, y: 1), .topLeading)
            }
        }

        public var unit: CGPoint { traits.unit }
        fileprivate var opposite: Self? { traits.opposite }
    }

    @TaggedCodable public enum Position: Hashable, Sendable {
        case anchor(anchor: CustomPlacement.Anchor)
        case coordinates(point: CGPoint, alignment: CGPoint = .zero)
    }

    @TaggedCodable public enum Size: Hashable, Sendable {
        case fixed(size: CGSize)
        case preserve
        case initial
    }

    public enum Unit: String, Hashable, Codable, Sendable {
        case points
        case percentage

        fileprivate func measure(_ value: CGFloat, along extent: CGFloat) -> CGFloat { self == .percentage ? extent * (value / 100) : value }
    }

    public let position: Position
    @Init(default: Size.preserve) public let size: Size
    @Init(default: Unit.points) public let unit: Unit
    @Init(default: false) public let rightToLeft: Bool

    fileprivate var opposite: Self? {
        switch position {
        case .anchor(let anchor): anchor.opposite.map { Self(position: .anchor(anchor: $0), size: size, unit: unit, rightToLeft: rightToLeft) }
        case .coordinates: nil
        }
    }

    fileprivate func placement(in bounds: CGRect, current: CGSize?, initial: CGSize?, centerGap: CGSize) -> WindowPlacement? {
        let measured: CGSize? =
            switch size {
            case .fixed(let size): CGSize(width: unit.measure(size.width, along: bounds.width), height: unit.measure(size.height, along: bounds.height))
            case .preserve: current
            case .initial: initial
            }
        return measured.flatMap { size in
            switch position {
            case .anchor(let anchor): WindowPlacement(size, at: anchor, in: bounds, centerGap: centerGap, rightToLeft: rightToLeft)
            case .coordinates(let point, let alignment):
                WindowPlacement(
                    size, at: CGPoint(x: bounds.minX + unit.measure(point.x, along: bounds.width), y: bounds.minY + unit.measure(point.y, along: bounds.height)), alignment: alignment, in: bounds)
            }
        }
    }
}

@TaggedCodable public enum WindowAction: Hashable, Sendable {
    case region(rect: CGRect)
    case aligned(size: CGSize, at: CGPoint, alignment: CGPoint)
    case custom(placement: CustomPlacement)
    case defaultSize(ratio: CGSize, maximum: CGSize)
    case maximize(axes: Set<LayoutAxis>)
    case move(delta: CGVector)
    case resize(edges: Set<Direction>, delta: CGVector, pinThreshold: Double = 0)
    case adjustSize(delta: CGSize, pinThreshold: Double = 0)
    case scale(factors: CGSize, minimum: CGSize? = nil)
    case proportional(from: CGRect)
    case fill(avoiding: [CGRect])

    public static func grid(cell: GridCell) -> Self { .region(rect: cell.region) }
    public static func inset(margins: PaddingInsets) -> Self { .region(rect: margins.insetting(GridCell().region)) }
    public static func edgeStrip(edge: Direction, fraction: Double) -> Self { .region(rect: GridCell().region.divided(atDistance: min(max(fraction, 0), 1), from: edge.rectEdge).slice) }
    public static func anchor(anchor: CustomPlacement.Anchor) -> Self { .custom(placement: CustomPlacement(position: .anchor(anchor: anchor))) }
    public static func resize(edge: Direction, delta: Double, pinThreshold: Double = 0) -> Self { .resize(edges: [edge], delta: edge.displacement(delta), pinThreshold: pinThreshold) }

    public var opposite: Self? {
        switch self {
        case .region(let rect): rect.midX == 0.5 && rect.midY == 0.5 ? self : .region(rect: CGRect(x: 1 - rect.maxX, y: 1 - rect.maxY, width: rect.width, height: rect.height))
        case .custom(let placement): placement.opposite.map(Self.custom(placement:))
        case .move(let delta): .move(delta: CGVector(dx: -delta.dx, dy: -delta.dy))
        case .resize(let edges, let delta, let pin): .resize(edges: edges, delta: CGVector(dx: -delta.dx, dy: -delta.dy), pinThreshold: pin)
        case .adjustSize(let delta, let pin): .adjustSize(delta: CGSize(width: -delta.width, height: -delta.height), pinThreshold: pin)
        case .scale(let factors, let minimum): factors.isPositiveFinite ? .scale(factors: CGSize(width: 1 / factors.width, height: 1 / factors.height), minimum: minimum) : nil
        case .aligned, .defaultSize, .maximize, .proportional, .fill: nil
        }
    }
}

@MemberwiseInit(.public) public struct WindowPlacement: Hashable, Codable, Sendable {
    public let frame: CGRect
    public let bounds: CGRect
    @Init(default: CGPoint.zero) public let alignment: CGPoint
    @Init(default: nil, label: "at") public let point: CGPoint?

    public init(frame: CGRect, bounds: CGRect, preservingEdgesOf original: CGRect) {
        self.init(
            frame: frame, bounds: bounds,
            alignment: CGPoint(x: frame.maxX == original.maxX && frame.minX != original.minX ? 1 : 0, y: frame.maxY == original.maxY && frame.minY != original.minY ? 1 : 0))
    }

    public init(region unit: CGRect, in bounds: CGRect, gaps: PaddingInsets) {
        let rect = unit.denormalized(in: bounds)
        let interior = { (distance: CGFloat, gap: Double) in distance <= .ulpOfOne ? 0 : max(0, gap) / 2 }
        let padding = PaddingInsets(top: interior(unit.minY, gaps.top), bottom: interior(1 - unit.maxY, gaps.bottom), left: interior(unit.minX, gaps.left), right: interior(1 - unit.maxX, gaps.right))
        self.init(frame: padding.insetting(rect, minimumSize: CGSize(width: 1, height: 1)).clamped(to: rect), bounds: bounds)
    }

    public init?(
        _ action: WindowAction, in workArea: CGRect, current: CGRect? = nil, initial: CGRect? = nil, lastApplied: CGRect? = nil, padding: PaddingPolicy = PaddingPolicy(), minimumSize: CGSize = .zero
    ) {
        let present = current?.finiteNonEmpty
        let latest = lastApplied?.finiteNonEmpty ?? present
        let gap = padding.windowGap.nonnegative
        let centerGap = padding.skipInnerGapForCentering ? CGSize.zero : gap
        func centered(_ frame: CGRect, along axes: Set<LayoutAxis>) -> Self {
            Self(frame: frame.clamped(to: workArea), bounds: workArea, alignment: CGPoint(x: axes.contains(.horizontal) ? 0.5 : 0, y: axes.contains(.vertical) ? 0.5 : 0))
        }
        let placed: Self? =
            switch action {
            case .region(let unit): unit.clippedToUnitSquare.map { region in Self(region: region, in: workArea, gaps: PaddingInsets(gap)) }
            case .aligned(let size, let point, let alignment): Self(size, at: point, alignment: alignment, in: workArea)
            case .custom(let placement): placement.placement(in: workArea, current: current?.size, initial: initial?.size, centerGap: centerGap)
            case .defaultSize(let ratio, let maximum):
                Self(CGSize(width: workArea.width * ratio.width, height: workArea.height * ratio.height).capped(to: maximum), at: .center, in: workArea, centerGap: centerGap)
            case .maximize(let axes):
                present.map { current in
                    let frame = axes.reduce(current) { rect, axis in
                        rect.spanning(max(1, workArea.size[keyPath: axis.length] - gap[keyPath: axis.length]), along: axis, centeredOn: workArea[keyPath: axis.center])
                    }
                    return centered(frame, along: axes)
                }
            case .move(let delta): delta.isFinite ? latest.map { latest in centered(latest.offsetBy(dx: delta.dx, dy: delta.dy), along: []) } : nil
            case .resize(let edges, let delta, let pin):
                delta.isFinite
                    ? latest.map { latest in
                        Self(
                            frame: latest.resized(at: edges, by: delta, pinnedWithin: pin, minimum: minimumSize, in: workArea), bounds: workArea,
                            alignment: CGPoint(x: edges.contains(.left) && !edges.contains(.right) ? 1 : 0, y: edges.contains(.up) && !edges.contains(.down) ? 1 : 0))
                    } : nil
            case .adjustSize(let delta, let pin): delta.isFinite ? latest.map { latest in Self(growing: latest, by: delta, pinnedWithin: pin, minimum: minimumSize, in: workArea) } : nil
            case .scale(let factors, let minimum):
                factors.isPositiveFinite
                    ? latest.map { latest in
                        let size = CGSize(width: latest.width * factors.width, height: latest.height * factors.height)
                        let axes = Set(LayoutAxis.allCases.filter { axis in factors[keyPath: axis.length] != 1 })
                        return centered(latest.rescaled(to: size, along: axes, minimum: minimum ?? minimumSize, in: workArea), along: axes)
                    } : nil
            case .proportional(let source): current?.mapped(from: source, to: workArea).map { frame in centered(frame, along: []) }
            case .fill(let obstacles): workArea.largestEmptyRect(avoiding: obstacles, gap: gap, minimumSize: minimumSize).map { frame in Self(frame: frame, bounds: workArea) }
            }
        switch placed {
        case let placed? where workArea.isFiniteNonEmpty && placed.frame.isFiniteNonEmpty: self = placed
        case .some, nil: return nil
        }
    }

    public init?(
        _ action: WindowAction, on display: Display, current: CGRect? = nil, initial: CGRect? = nil, lastApplied: CGRect? = nil, padding: PaddingPolicy = PaddingPolicy(), minimumSize: CGSize = .zero
    ) { self.init(action, in: display.paddedBounds(using: padding), current: current, initial: initial, lastApplied: lastApplied, padding: padding, minimumSize: minimumSize) }

    private init(growing rect: CGRect, by delta: CGSize, pinnedWithin threshold: Double, minimum: CGSize, in bounds: CGRect) {
        let grown = LayoutAxis.allCases.filter { axis in delta[keyPath: axis.length] != 0 }.reduce((frame: rect.clamped(to: bounds), alignment: CGPoint.zero)) { grown, axis in
            let change = delta[keyPath: axis.length]
            let (near, far) = axis.edges
            let isPinned = { (edge: Direction) in abs(rect[keyPath: edge.coordinate] - bounds[keyPath: edge.coordinate]) <= threshold }
            let extend = { (edge: Direction) in grown.frame.resized(at: [edge], by: edge.displacement(change), pinnedWithin: threshold, minimum: minimum, in: bounds) }
            let (frame, aligned): (CGRect, CGFloat) =
                switch (isPinned(near), isPinned(far)) {
                case (true, false): (extend(far), 0)
                case (false, true): (extend(near), 1)
                case (true, true), (false, false):
                    (grown.frame.rescaled(to: CGSize(width: rect.width + delta.width, height: rect.height + delta.height), along: [axis], minimum: minimum, in: bounds), 0.5)
                }
            var alignment = grown.alignment
            alignment[keyPath: axis.coordinate] = aligned
            return (frame, alignment)
        }
        self.init(frame: grown.frame, bounds: bounds, alignment: grown.alignment)
    }

    fileprivate init?(_ size: CGSize, at point: CGPoint, alignment: CGPoint, in bounds: CGRect, gap: CGSize = .zero) {
        let room = size.capped(to: bounds.size)
        let fitted = CGSize(width: max(min(1, room.width), room.width - gap.width), height: max(min(1, room.height), room.height - gap.height))
        let origin = CGPoint(x: point.x - fitted.width * alignment.x, y: point.y - fitted.height * alignment.y)
        switch fitted {
        case _ where size.isPositiveFinite && origin.isFinite: self.init(frame: CGRect(origin: origin, size: fitted).clamped(to: bounds), bounds: bounds, alignment: alignment, at: point)
        default: return nil
        }
    }

    fileprivate init?(_ size: CGSize, at anchor: CustomPlacement.Anchor, in bounds: CGRect, centerGap: CGSize, rightToLeft: Bool = false) {
        let unit = rightToLeft ? CGPoint(x: 1 - anchor.unit.x, y: anchor.unit.y) : anchor.unit
        self.init(size, at: CGPoint(x: bounds.minX + bounds.width * unit.x, y: bounds.minY + bounds.height * unit.y), alignment: unit, in: bounds, gap: anchor == .center ? centerGap : .zero)
    }

    public func frame(accepting size: CGSize) -> CGRect? {
        let point = point ?? CGPoint(x: frame.minX + frame.width * alignment.x, y: frame.minY + frame.height * alignment.y)
        let origin = CGPoint(x: point.x - size.width * alignment.x, y: point.y - size.height * alignment.y)
        let fitted = CGPoint(x: max(bounds.minX, min(origin.x, bounds.maxX - size.width)), y: max(bounds.minY, min(origin.y, bounds.maxY - size.height)))
        let isPlaceable = size.isPositiveFinite && bounds.isFiniteNonEmpty && frame.isFiniteNonEmpty && point.isFinite && alignment.isFinite
        return isPlaceable ? (size == frame.size ? frame : CGRect(origin: fitted, size: size)) : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    // --- [RESIZING]

    fileprivate func spanning(_ length: CGFloat, along axis: LayoutAxis, centeredOn center: CGFloat) -> CGRect {
        var rect = self
        rect.size[keyPath: axis.length] = length
        rect.origin[keyPath: axis.coordinate] = center - length / 2
        return rect
    }

    fileprivate func rescaled(to target: CGSize, along axes: Set<LayoutAxis>, minimum: CGSize, in bounds: CGRect) -> CGRect {
        axes.reduce(self) { rect, axis in
            let limit = minimum[keyPath: axis.length]
            let least = limit.isFinite && limit >= 0 ? limit : 1
            return rect.spanning(min(bounds.size[keyPath: axis.length], max(least, target[keyPath: axis.length])), along: axis, centeredOn: self[keyPath: axis.center])
        }.clamped(to: bounds)
    }

    fileprivate func resized(at edges: Set<Direction>, by delta: CGVector, pinnedWithin threshold: Double, minimum: CGSize, in bounds: CGRect) -> CGRect {
        LayoutAxis.allCases.reduce(into: self) { rect, axis in
            let (near, far) = axis.edges
            let (lower, upper) = (bounds[keyPath: near.coordinate], bounds[keyPath: far.coordinate])
            let least = min(minimum[keyPath: axis.length].positiveFinite ?? 1, upper - lower)
            let moved = { (edge: Direction, limit: CGFloat) -> CGFloat in
                let value = self[keyPath: edge.coordinate]
                return edges.contains(edge) ? value + delta[keyPath: axis.delta] : abs(value - limit) <= threshold ? limit : value
            }
            let (start, end) = (moved(near, lower), moved(far, upper))
            let (fixedStart, fixedEnd) = (max(lower, min(upper - least, start)), min(max(lower + least, end), upper))
            let interval: (start: CGFloat, end: CGFloat) =
                switch (edges.contains(near), edges.contains(far)) {
                case (true, false): (max(lower, min(fixedEnd - least, start)), fixedEnd)
                case (false, true): (fixedStart, min(upper, max(fixedStart + least, end)))
                case (true, true), (false, false):
                    {
                        let length = min(upper - lower, max(least, end - start))
                        let origin = min(max(start, lower), upper - length)
                        return (origin, origin + length)
                    }()
                }
            rect.origin[keyPath: axis.coordinate] = interval.start
            rect.size[keyPath: axis.length] = interval.end - interval.start
        }
    }

    // --- [EMPTY_SPACE]

    var clippedToUnitSquare: CGRect? {
        let unit = GridCell().region
        let region = size.isPositiveFinite && isFiniteNonEmpty ? (unit.contains(self) ? self : intersection(unit)) : .null
        return region.isEmpty ? nil : region
    }

    fileprivate func largestEmptyRect(avoiding obstacles: some Sequence<CGRect>, gap: CGSize = .zero, minimumSize: CGSize = .zero) -> CGRect? {
        let margin = gap.nonnegative
        let occupied = obstacles.compactMap { obstacle in obstacle.finiteNonEmpty?.insetBy(dx: -margin.width, dy: -margin.height).intersection(self).finiteNonEmpty }
        let isRoomy = isFiniteNonEmpty && width >= minimumSize.width && height >= minimumSize.height && !occupied.contains(self)
        return isRoomy ? (occupied.isEmpty ? standardized : largestRect(between: occupied, minimumSize: minimumSize)) : nil
    }

    private func largestRect(between occupied: [CGRect], minimumSize: CGSize) -> CGRect? {
        let xs = chain(CollectionOfOne(self), occupied).gridLines(along: .horizontal)
        var events: [(y: CGFloat, start: Int, end: Int, change: Int)] = Array(capacity: occupied.count * 2) { events in
            occupied.forEach { rect in
                let (start, end) = (xs.partitioningIndex { x in x >= rect.minX }, xs.partitioningIndex { x in x >= rect.maxX })
                events.append((rect.minY, start, end, 1))
                events.append((rect.maxY, start, end, -1))
            }
        }
        events.sort { lhs, rhs in lhs.y < rhs.y }
        func larger(_ best: CGRect?, _ candidate: CGRect) -> CGRect {
            best.map { best in
                let (area, prior) = (candidate.areaMagnitude, best.areaMagnitude)
                let isPreferred = area == prior ? (candidate.minX, candidate.maxX, candidate.minY, candidate.maxY) < (best.minX, best.maxX, best.minY, best.maxY) : area > prior
                return isPreferred ? candidate : best
            } ?? candidate
        }
        var (coverage, tops) = (Array(repeating: 0, count: xs.count), Array(repeating: minY, count: xs.count - 1))
        var (bars, best): ([(start: Int, top: CGFloat)], CGRect?) = ([], nil)
        bars.reserveCapacity(tops.count + 1)
        func close(at column: Int, below top: CGFloat, to bottom: CGFloat) {
            let cut = bars.startOfSuffix { bar in bar.top < top }
            best = bars[cut...].reduce(best) { best, bar in
                let candidate = CGRect(x: xs[bar.start], y: bar.top, width: xs[column] - xs[bar.start], height: bottom - bar.top)
                return candidate.width >= minimumSize.width && candidate.height >= minimumSize.height ? larger(best, candidate) : best
            }
            bars.append((column, top))
            bars[cut].top = top
            let continues = (cut == 0 ? bottom : bars[cut - 1].top) == top
            bars.removeLast(bars.count - cut - (continues ? 0 : 1))
        }
        func scan(to bottom: CGFloat) {
            var covering = 0
            tops.indices.forEach { column in
                covering += coverage[column]
                tops[column] = covering == 0 ? tops[column] : bottom
                close(at: column, below: tops[column], to: bottom)
            }
            close(at: tops.endIndex, below: bottom, to: bottom)
        }
        events.lazy.prefix { $0.y < maxY }.chunked(on: \.y).forEach { edge, changes in
            scan(to: edge)
            changes.forEach { event in
                coverage[event.start] += event.change
                coverage[event.end] -= event.change
            }
        }
        scan(to: maxY)
        return best
    }
}
