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
        case macOSCenter

        public var unit: CGPoint {
            switch self {
            case .topLeading: .zero
            case .top: CGPoint(x: 0.5, y: 0)
            case .topTrailing: CGPoint(x: 1, y: 0)
            case .leading: CGPoint(x: 0, y: 0.5)
            case .center: CGPoint(x: 0.5, y: 0.5)
            case .trailing: CGPoint(x: 1, y: 0.5)
            case .bottomLeading: CGPoint(x: 0, y: 1)
            case .bottom: CGPoint(x: 0.5, y: 1)
            case .bottomTrailing: CGPoint(x: 1, y: 1)
            case .macOSCenter: CGPoint(x: 0.5, y: 0.25)
            }
        }
    }

    @TaggedCodable public enum Position: Hashable, Sendable {
        case anchor(anchor: CustomPlacement.Anchor)
        case coordinates(point: CGPoint)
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

    fileprivate func placement(in bounds: CGRect, current: CGSize?, initial: CGSize?, centerGap: Double) -> WindowPlacement? {
        let measured: CGSize? =
            switch size {
            case .fixed(let size): CGSize(width: unit.measure(size.width, along: bounds.width), height: unit.measure(size.height, along: bounds.height))
            case .preserve: current
            case .initial: initial
            }
        return measured.flatMap { size in
            switch position {
            case .anchor(let anchor): WindowPlacement(size, at: anchor, in: bounds, centerGap: centerGap)
            case .coordinates(let point):
                WindowPlacement(
                    size, at: CGPoint(x: bounds.minX + unit.measure(point.x, along: bounds.width), y: bounds.minY + unit.measure(point.y, along: bounds.height)), alignment: .zero, in: bounds)
            }
        }
    }
}

@TaggedCodable public enum WindowAction: Hashable, Sendable {
    case region(rect: CGRect)
    case aligned(size: CGSize, at: CGPoint, alignment: CGPoint)
    case custom(placement: CustomPlacement)
    case reasonableSize(ratio: Double = 0.6, maximum: CGSize = CGSize(width: 1025, height: 900))
    case maximizeAxis(axis: LayoutAxis)
    case move(delta: CGVector)
    case resize(edges: Set<Direction>, delta: CGVector, pinThreshold: Double = 0)
    case adjustSize(axis: LayoutAxis, delta: Double, pinThreshold: Double = 0)
    case scale(axes: Set<LayoutAxis>, factor: Double, minimum: CGSize? = nil)
    case proportional(from: CGRect)
    case fill(avoiding: [CGRect])

    public static func resize(edge: Direction, delta: Double, pinThreshold: Double = 0) -> Self { .resize(edges: [edge], delta: edge.displacement(delta), pinThreshold: pinThreshold) }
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

    public init?(
        _ action: WindowAction, in workArea: CGRect, current: CGRect? = nil, initial: CGRect? = nil, lastApplied: CGRect? = nil, padding: PaddingPolicy = PaddingPolicy(),
        minimumSize: CGSize = CGSize(width: 100, height: 100)
    ) {
        var present: CGRect? { current.flatMap { $0.isFiniteNonEmpty ? $0 : nil } }
        var latest: CGRect? { lastApplied?.isFiniteNonEmpty == true ? lastApplied : present }
        let gap = padding.windowGap.isFinite ? max(0, padding.windowGap) : 0
        let centerGap = padding.skipInnerGapForCentering ? 0 : gap
        let placed: Self? =
            switch action {
            case _ where !workArea.isFiniteNonEmpty: nil
            case .reasonableSize(let ratio, _) where !ratio.isFinite || ratio <= 0: nil
            case .scale(_, let factor, _) where !factor.isFinite || factor <= 0: nil
            case .move(let delta) where !delta.isFinite, .resize(_, let delta, _) where !delta.isFinite: nil
            case .adjustSize(_, let delta, _) where !delta.isFinite: nil
            case .region(let unit): unit.clippedToUnitSquare.map { region in Self(region: region, in: workArea, gap: gap) }
            case .aligned(let size, let point, let alignment): Self(size, at: point, alignment: alignment, in: workArea)
            case .custom(let placement): placement.placement(in: workArea, current: current?.size, initial: initial?.size, centerGap: centerGap)
            case .reasonableSize(let ratio, let maximum):
                Self(CGSize(width: min(workArea.width * ratio, maximum.width), height: min(workArea.height * ratio, maximum.height)), at: .center, in: workArea, centerGap: centerGap)
            case .maximizeAxis(let axis):
                present.map { current in
                    let frame = current.spanning(max(1, workArea.size[keyPath: axis.length] - gap), along: axis, centeredOn: workArea[keyPath: axis.center])
                    return Self(frame: frame.clamped(to: workArea), bounds: workArea, alignment: axis.point(0.5))
                }
            case .move(let delta): latest.map { latest in Self(frame: latest.offsetBy(dx: delta.dx, dy: delta.dy).clamped(to: workArea), bounds: workArea) }
            case .resize(let edges, let delta, let pin):
                latest.map { latest in
                    Self(
                        frame: Self.resized(latest, edges: edges, delta: delta, pin: pin, minimum: minimumSize, in: workArea), bounds: workArea,
                        alignment: CGPoint(x: edges.contains(.left) && !edges.contains(.right) ? 1 : 0, y: edges.contains(.up) && !edges.contains(.down) ? 1 : 0))
                }
            case .adjustSize(let axis, let delta, let pin):
                latest.map { latest in
                    let (near, far) = axis.edges
                    let alignment = Self.pinnedAlignment(of: latest, along: axis, in: workArea, threshold: pin)
                    let grown = { (edge: Direction) in Self.resized(latest, edges: [edge], delta: edge.displacement(delta), pin: pin, minimum: minimumSize, in: workArea) }
                    let frame =
                        switch alignment {
                        case 0: grown(far)
                        case 1: grown(near)
                        default: Self.rescaled(latest, along: [axis], minimum: minimumSize, in: workArea) { length in length + delta }
                        }
                    return Self(frame: frame, bounds: workArea, alignment: axis.point(alignment))
                }
            case .scale(let axes, let factor, let minimum):
                latest.map { latest in
                    Self(
                        frame: Self.rescaled(latest, along: axes, minimum: minimum ?? minimumSize, in: workArea) { length in length * factor }, bounds: workArea,
                        alignment: CGPoint(x: axes.contains(.horizontal) ? 0.5 : 0, y: axes.contains(.vertical) ? 0.5 : 0))
                }
            case .proportional(let source): current?.mapped(from: source, to: workArea).map { frame in Self(frame: frame.clamped(to: workArea), bounds: workArea) }
            case .fill(let obstacles): workArea.largestEmptyRect(avoiding: obstacles, gap: gap, minimumSize: minimumSize).map { frame in Self(frame: frame, bounds: workArea) }
            }
        switch placed {
        case let placed? where placed.frame.isFiniteNonEmpty: self = placed
        case .some, nil: return nil
        }
    }

    public init?(
        _ action: WindowAction, on display: Display, current: CGRect? = nil, initial: CGRect? = nil, lastApplied: CGRect? = nil, padding: PaddingPolicy = PaddingPolicy(),
        minimumSize: CGSize = CGSize(width: 100, height: 100)
    ) { self.init(action, in: display.paddedBounds(using: padding), current: current, initial: initial, lastApplied: lastApplied, padding: padding, minimumSize: minimumSize) }

    private init(region unit: CGRect, in bounds: CGRect, gap: CGFloat) {
        let rect = unit.denormalized(in: bounds)
        let padding = PaddingInsets(
            top: unit.minY > 0 ? gap / 2 : 0, bottom: unit.maxY < 1 - CGFloat.ulpOfOne ? gap / 2 : 0, left: unit.minX > 0 ? gap / 2 : 0, right: unit.maxX < 1 - CGFloat.ulpOfOne ? gap / 2 : 0)
        let inset = padding.insetting(rect, minimumSize: CGSize(width: 1, height: 1))
        self.init(frame: rect.contains(inset) ? inset : inset.clamped(to: rect), bounds: bounds)
    }

    fileprivate init?(_ size: CGSize, at point: CGPoint, alignment: CGPoint, in bounds: CGRect, gap: Double = 0) {
        switch size {
        case _ where !size.isPositiveFinite || !point.isFinite || !alignment.isFinite: return nil
        default: break
        }
        let room = size.capped(to: bounds.size)
        let fitted = CGSize(width: max(min(1, room.width), room.width - gap), height: max(min(1, room.height), room.height - gap))
        let origin = CGPoint(x: point.x - fitted.width * alignment.x, y: point.y - fitted.height * alignment.y)
        self.init(frame: CGRect(origin: origin, size: fitted).clamped(to: bounds), bounds: bounds, alignment: alignment, at: point)
    }

    fileprivate init?(_ size: CGSize, at anchor: CustomPlacement.Anchor, in bounds: CGRect, centerGap: Double) {
        let unit = anchor.unit
        self.init(
            size, at: CGPoint(x: bounds.minX + bounds.width * unit.x, y: bounds.minY + bounds.height * unit.y), alignment: unit, in: bounds,
            gap: anchor == .center || anchor == .macOSCenter ? centerGap : 0)
    }

    // --- [RESOLUTION] ------------------------------------------------------------------

    public static func gridRegion(columns: Int = 1, rows: Int = 1, column: Int = 0, row: Int = 0, columnSpan: Int = 1, rowSpan: Int = 1) -> CGRect {
        let cell = { (count: Int, index: Int, span: Int) -> (start: Double, length: Double) in
            let count = max(1, count)
            let start = min(max(0, index), count - 1)
            return (Double(start) / Double(count), Double(min(max(1, span), count - start)) / Double(count))
        }
        let (x, y) = (cell(columns, column, columnSpan), cell(rows, row, rowSpan))
        return CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
    }

    public func frame(accepting size: CGSize) -> CGRect? {
        let point = point ?? CGPoint(x: frame.minX + frame.width * alignment.x, y: frame.minY + frame.height * alignment.y)
        let (x, y) = (point.x - size.width * alignment.x, point.y - size.height * alignment.y)
        return switch (size.isPositiveFinite && bounds.isFiniteNonEmpty && frame.isFiniteNonEmpty && point.isFinite && alignment.isFinite, size == frame.size) {
        case (false, _): nil
        case (true, true): frame
        case (true, false): CGRect(x: max(bounds.minX, min(x, bounds.maxX - size.width)), y: max(bounds.minY, min(y, bounds.maxY - size.height)), width: size.width, height: size.height)
        }
    }

    // --- [RESIZING] --------------------------------------------------------------------

    private static func resized(_ rect: CGRect, edges: Set<Direction>, delta: CGVector, pin: Double, minimum: CGSize, in bounds: CGRect) -> CGRect {
        let span = { (axis: LayoutAxis, delta: CGFloat, minimum: CGFloat) -> (origin: CGFloat, length: CGFloat) in
            let (near, far) = axis.edges
            let (lower, upper) = (bounds[keyPath: near.coordinate], bounds[keyPath: far.coordinate])
            let least = min(minimum.isFinite && minimum > 0 ? minimum : 1, upper - lower)
            let moving = (near: edges.contains(near), far: edges.contains(far))
            let moved = { (edge: Direction, limit: CGFloat, moving: Bool) -> CGFloat in
                let value = rect[keyPath: edge.coordinate]
                return moving ? value + delta : abs(value - limit) <= pin ? limit : value
            }
            let (start, end) = (moved(near, lower, moving.near), moved(far, upper, moving.far))
            let (fixedStart, fixedEnd) = (max(lower, min(upper - least, start)), min(max(lower + least, end), upper))
            let length = min(upper - lower, max(least, end - start))
            let interval = { (start: CGFloat, end: CGFloat) -> (origin: CGFloat, length: CGFloat) in (start, end - start) }
            return switch moving {
            case (true, false): interval(max(lower, min(fixedEnd - least, start)), fixedEnd)
            case (false, true): interval(fixedStart, min(upper, max(fixedStart + least, end)))
            case (true, true), (false, false): (min(max(start, lower), upper - length), length)
            }
        }
        let (x, y) = (span(.horizontal, delta.dx, minimum.width), span(.vertical, delta.dy, minimum.height))
        return CGRect(x: x.origin, y: y.origin, width: x.length, height: y.length)
    }

    private static func rescaled(_ rect: CGRect, along axes: Set<LayoutAxis>, minimum: CGSize, in bounds: CGRect, _ length: (CGFloat) -> CGFloat) -> CGRect {
        axes.reduce(rect) { (rect: CGRect, axis: LayoutAxis) -> CGRect in
            let limit = minimum[keyPath: axis.length]
            let least = limit.isFinite && limit >= 0 ? limit : 1
            let span = min(bounds.size[keyPath: axis.length], max(least, length(rect.size[keyPath: axis.length])))
            return rect.spanning(span, along: axis, centeredOn: rect[keyPath: axis.center])
        }.clamped(to: bounds)
    }

    private static func pinnedAlignment(of rect: CGRect, along axis: LayoutAxis, in bounds: CGRect, threshold: Double) -> CGFloat {
        let pinned = { (edge: Direction) in abs(rect[keyPath: edge.coordinate] - bounds[keyPath: edge.coordinate]) <= threshold }
        let (near, far) = (pinned(axis.edges.near), pinned(axis.edges.far))
        return near == far ? 0.5 : near ? 0 : 1
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    var clippedToUnitSquare: CGRect? {
        let unit = WindowPlacement.gridRegion()
        let region = size.isPositiveFinite && isFiniteNonEmpty ? (unit.contains(self) ? self : intersection(unit)) : .null
        return region.isEmpty ? nil : region
    }

    public func largestEmptyRect(avoiding obstacles: some Sequence<CGRect>, gap: CGFloat = 0, minimumSize: CGSize = .zero) -> CGRect? {
        switch (width, height) {
        case (minimumSize.width..., minimumSize.height...) where isFiniteNonEmpty: break
        default: return nil
        }
        let gap = gap.isFinite ? max(0, gap) : 0
        let occupied = obstacles.compactMap { obstacle -> CGRect? in
            let rect = obstacle.isFiniteNonEmpty ? obstacle.insetBy(dx: -gap, dy: -gap).intersection(self) : .null
            return rect.isFiniteNonEmpty ? rect : nil
        }
        switch occupied.count {
        case 0: return standardized
        case _ where occupied.contains(self): return nil
        default: break
        }
        let xs = chain(CollectionOfOne(self), occupied).gridLines(along: .horizontal)
        var events: [(y: CGFloat, start: Int, end: Int, change: Int)] = Array(capacity: occupied.count * 2) { events in
            occupied.forEach { rect in
                let (start, end) = (xs.partitioningIndex { x in x >= rect.minX }, xs.partitioningIndex { x in x >= rect.maxX })
                events.append((rect.minY, start, end, 1))
                events.append((rect.maxY, start, end, -1))
            }
        }
        events.sort { lhs, rhs in lhs.y < rhs.y }
        func preferred(_ candidate: CGRect, over best: CGRect) -> Bool {
            let (area, prior) = (candidate.width * candidate.height, best.width * best.height)
            switch area {
            case _ where area != prior: return area > prior
            case _ where !area.isNormal:
                let (lhs, rhs) = (candidate.areaMagnitude, best.areaMagnitude)
                return lhs == rhs ? precedes(candidate, best) : lhs > rhs
            default: return precedes(candidate, best)
            }
        }
        func precedes(_ lhs: CGRect, _ rhs: CGRect) -> Bool { (lhs.minX, lhs.maxX, lhs.minY, lhs.maxY) < (rhs.minX, rhs.maxX, rhs.minY, rhs.maxY) }
        var (coverage, tops) = (Array(repeating: 0, count: xs.count), Array(repeating: minY, count: xs.count - 1))
        var (bars, best): ([(start: Int, top: CGFloat)], CGRect?) = ([], nil)
        bars.reserveCapacity(tops.count)
        func close(at column: Int, below top: CGFloat, to bottom: CGFloat) {
            let previous = bars.last?.top ?? bottom
            switch top {
            case previous: return
            case ..<previous:
                bars.append((column, top))
                return
            default: break
            }
            let cut = bars.startOfSuffix { bar in bar.top < top }
            let start = bars[cut].start
            best = bars[cut...].reduce(best) { best, bar in
                let (width, height) = (xs[column] - xs[bar.start], bottom - bar.top)
                switch (width, height) {
                case (minimumSize.width..., minimumSize.height...):
                    let candidate = CGRect(x: xs[bar.start], y: bar.top, width: width, height: height)
                    return best.map { preferred(candidate, over: $0) ? candidate : $0 } ?? candidate
                default: return best
                }
            }
            bars.removeLast(bars.count - cut)
            switch bars.last?.top ?? bottom {
            case top: break
            default: bars.append((start, top))
            }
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

    fileprivate func spanning(_ length: CGFloat, along axis: LayoutAxis, centeredOn center: CGFloat) -> CGRect {
        switch axis {
        case .horizontal: CGRect(x: center - length / 2, y: minY, width: length, height: height)
        case .vertical: CGRect(x: minX, y: center - length / 2, width: width, height: length)
        }
    }
}
