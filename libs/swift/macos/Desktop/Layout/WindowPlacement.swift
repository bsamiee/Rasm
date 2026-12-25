internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayoutAxis: String, Hashable, Codable, Sendable {
    case horizontal
    case vertical

    public var opposite: Self {
        switch self {
        case .horizontal: .vertical
        case .vertical: .horizontal
        }
    }

    package var lanes: (length: KeyPath<CGSize, CGFloat>, center: KeyPath<CGRect, CGFloat>, edges: (near: DisplayDirection, far: DisplayDirection)) {
        switch self {
        case .horizontal: (\.width, \.midX, (.left, .right))
        case .vertical: (\.height, \.midY, (.up, .down))
        }
    }

    fileprivate func point(_ value: CGFloat) -> CGPoint {
        switch self {
        case .horizontal: CGPoint(x: value, y: 0)
        case .vertical: CGPoint(x: 0, y: value)
        }
    }
}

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

        fileprivate func measure(_ value: CGFloat, along extent: CGFloat) -> CGFloat {
            switch self {
            case .points: value
            case .percentage: extent * (value / 100)
            }
        }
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
        return measured.map { size in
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
    case resize(edges: Set<DisplayDirection>, delta: CGVector, pinThreshold: Double = 0)
    case adjustSize(axis: LayoutAxis, delta: Double, pinThreshold: Double = 0)
    case scale(axes: Set<LayoutAxis>, factor: Double, minimum: CGSize? = nil)
    case proportional(from: CGRect)
    case fill(avoiding: [CGRect])

    public static func resize(edge: DisplayDirection, delta: Double, pinThreshold: Double = 0) -> Self { .resize(edges: [edge], delta: edge.displacement(delta), pinThreshold: pinThreshold) }
}

@MemberwiseInit(.public) public struct WindowPlacement: Hashable, Codable, Sendable {
    public let frame: CGRect
    public let bounds: CGRect
    @Init(.public, default: CGPoint.zero) private let alignment: CGPoint
    @Init(.public, default: nil, label: "at") private let point: CGPoint?

    public init(frame: CGRect, bounds: CGRect, preservingEdgesOf original: CGRect) {
        self.init(
            frame: frame, bounds: bounds,
            alignment: CGPoint(x: frame.maxX == original.maxX && frame.minX != original.minX ? 1 : 0, y: frame.maxY == original.maxY && frame.minY != original.minY ? 1 : 0))
    }

    fileprivate init(_ size: CGSize, at point: CGPoint, alignment: CGPoint, in bounds: CGRect, gap: Double = 0) {
        let fitted = CGSize(width: min(bounds.width, max(1, min(size.width, bounds.width) - gap)), height: min(bounds.height, max(1, min(size.height, bounds.height) - gap)))
        let origin = CGPoint(x: point.x - fitted.width * alignment.x, y: point.y - fitted.height * alignment.y)
        self.init(frame: CGRect(origin: origin, size: fitted).clamped(to: bounds), bounds: bounds, alignment: alignment, at: point)
    }

    fileprivate init(_ size: CGSize, at anchor: CustomPlacement.Anchor, in bounds: CGRect, centerGap: Double) {
        let (unit, interior) = (anchor.unit, 0.ulp..<1)
        self.init(
            size, at: CGPoint(x: bounds.minX + bounds.width * unit.x, y: bounds.minY + bounds.height * unit.y), alignment: unit, in: bounds,
            gap: interior.contains(unit.x) && interior.contains(unit.y) ? centerGap : 0)
    }

    // --- [RESOLUTION]

    public static func gridRegion(columns: Int = 1, rows: Int = 1, column: Int = 0, row: Int = 0, columnSpan: Int = 1, rowSpan: Int = 1) -> CGRect {
        let cell = { (count: Int, index: Int, span: Int) -> (start: Double, length: Double) in
            let (count, start) = (max(1, count), min(max(0, index), max(1, count) - 1))
            return (Double(start) / Double(count), Double(min(max(1, span), count - start)) / Double(count))
        }
        let (x, y) = (cell(columns, column, columnSpan), cell(rows, row, rowSpan))
        return CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
    }

    public init?(
        _ action: WindowAction, in workArea: CGRect, current: CGRect? = nil, initial: CGRect? = nil, lastApplied: CGRect? = nil, padding: PaddingPolicy = PaddingPolicy(),
        minimumSize: CGSize = CGSize(width: 100, height: 100)
    ) {
        let latest = [lastApplied, current].compacted().first(where: \.isFiniteNonEmpty)
        let gap = max(0, padding.windowGap)
        let centerGap = padding.skipInnerGapForCentering ? 0 : gap
        let placed: Self? =
            switch action {
            case .region(let unit):
                Self(
                    frame: PaddingInsets(
                        top: unit.minY > 0 ? gap / 2 : 0, bottom: unit.maxY < 1 - CGFloat.ulpOfOne ? gap / 2 : 0, left: unit.minX > 0 ? gap / 2 : 0,
                        right: unit.maxX < 1 - CGFloat.ulpOfOne ? gap / 2 : 0
                    ).insetting(unit.denormalized(in: workArea), minimumSize: CGSize(width: 1, height: 1)), bounds: workArea)
            case .aligned(let size, let point, let alignment): Self(size, at: point, alignment: alignment, in: workArea)
            case .custom(let placement): placement.placement(in: workArea, current: current?.size, initial: initial?.size, centerGap: centerGap)
            case .reasonableSize(let ratio, let maximum):
                Self(CGSize(width: min(workArea.width * ratio, maximum.width), height: min(workArea.height * ratio, maximum.height)), at: .center, in: workArea, centerGap: centerGap)
            case .maximizeAxis(let axis):
                current.map { current in
                    let frame = current.spanning(max(1, workArea.size[keyPath: axis.lanes.length] - gap), along: axis, centeredOn: workArea[keyPath: axis.lanes.center])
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
                    let (near, far) = axis.lanes.edges
                    let alignment = Self.pinnedAlignment(of: latest, along: axis, in: workArea, threshold: pin)
                    let grown = { (edge: DisplayDirection) in Self.resized(latest, edges: [edge], delta: edge.displacement(delta), pin: pin, minimum: minimumSize, in: workArea) }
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
            case .proportional(let source):
                current.flatMap { current in source.isFiniteNonEmpty ? Self(frame: current.normalized(in: source).denormalized(in: workArea).clamped(to: workArea), bounds: workArea) : nil }
            case .fill(let obstacles): Self.largestEmptyRect(in: workArea, avoiding: obstacles, gap: gap, minimum: minimumSize).map { frame in Self(frame: frame, bounds: workArea) }
            }
        switch placed {
        case let placed? where placed.frame.isFiniteNonEmpty && workArea.isFiniteNonEmpty: self = placed
        case .some, nil: return nil
        }
    }

    public init?(
        _ action: WindowAction, on display: Display, current: CGRect? = nil, initial: CGRect? = nil, lastApplied: CGRect? = nil, padding: PaddingPolicy = PaddingPolicy(),
        minimumSize: CGSize = CGSize(width: 100, height: 100)
    ) { self.init(action, in: display.paddedBounds(using: padding), current: current, initial: initial, lastApplied: lastApplied, padding: padding, minimumSize: minimumSize) }

    private static func largestEmptyRect(in bounds: CGRect, avoiding obstacles: [CGRect], gap: Double, minimum: CGSize) -> CGRect? {
        let clipped = obstacles.filter(\.isFiniteNonEmpty).map { obstacle in obstacle.insetBy(dx: -gap, dy: -gap).intersection(bounds) }.filter(\.isFiniteNonEmpty)
        let xs = Set([bounds.minX, bounds.maxX] + clipped.flatMap { rect in [rect.minX, rect.maxX] }).sorted()
        let ys = Set([bounds.minY, bounds.maxY] + clipped.flatMap { rect in [rect.minY, rect.maxY] }).sorted()
        let events = Dictionary(
            grouping: clipped.flatMap { rect in
                let start = xs.partitioningIndex { x in x >= rect.minX }
                let end = xs.partitioningIndex { x in x >= rect.maxX }
                return [(y: rect.minY, start: start, end: end, change: 1), (y: rect.maxY, start: start, end: end, change: -1)]
            }, by: \.y)
        let rank = { (rect: CGRect) in (rect.width * rect.height, -rect.minX, -rect.maxX, -rect.minY, -rect.maxY) }
        return ys.adjacentPairs().reduce(into: (coverage: Array(repeating: 0, count: xs.count), tops: Array(repeating: bounds.minY, count: xs.count - 1), best: CGRect?.none)) { state, row in
            let (top, bottom) = row
            events[top]?.forEach { event in
                state.coverage[event.start] += event.change
                state.coverage[event.end] -= event.change
            }
            state.tops = zip(state.tops, state.coverage.dropLast().reductions(+)).map { previous, covering in covering == 0 ? previous : bottom }
            state.best =
                chain(state.tops, CollectionOfOne(bottom)).enumerated().reduce(into: (stack: [(start: Int, top: CGFloat)](), best: state.best)) {
                    (sweep: inout (stack: [(start: Int, top: CGFloat)], best: CGRect?), bar: (offset: Int, element: CGFloat)) in
                    let cut = sweep.stack.partitioningIndex { prior in prior.top < bar.element }
                    let start = sweep.stack[cut...].first?.start ?? bar.offset
                    sweep.best = sweep.stack[cut...].reduce(sweep.best) { (best: CGRect?, prior: (start: Int, top: CGFloat)) -> CGRect? in
                        let candidate = CGRect(x: xs[prior.start], y: prior.top, width: xs[bar.offset] - xs[prior.start], height: bottom - prior.top)
                        return candidate.width >= minimum.width && candidate.height >= minimum.height ? best.map { best in rank(best) < rank(candidate) ? candidate : best } ?? candidate : best
                    }
                    sweep.stack.replaceSubrange(cut..., with: CollectionOfOne((start: start, top: bar.element)))
                }.best
        }.best
    }

    public func frame(accepting size: CGSize) -> CGRect? {
        let point = point ?? CGPoint(x: frame.minX + frame.width * alignment.x, y: frame.minY + frame.height * alignment.y)
        let (x, y) = (point.x - size.width * alignment.x, point.y - size.height * alignment.y)
        return switch (size.isPositiveFinite && bounds.isFiniteNonEmpty, size == frame.size) {
        case (false, _): nil
        case (true, true): frame
        case (true, false): CGRect(x: max(bounds.minX, min(x, bounds.maxX - size.width)), y: max(bounds.minY, min(y, bounds.maxY - size.height)), width: size.width, height: size.height)
        }
    }

    // --- [RESIZING]

    private static func resized(_ rect: CGRect, edges: Set<DisplayDirection>, delta: CGVector, pin: Double, minimum: CGSize, in bounds: CGRect) -> CGRect {
        let span = { (axis: LayoutAxis, delta: CGFloat, minimum: CGFloat) -> (origin: CGFloat, length: CGFloat) in
            let (near, far) = axis.lanes.edges
            let (lower, upper) = (bounds[keyPath: near.coordinate], bounds[keyPath: far.coordinate])
            let least = min(max(1, minimum), upper - lower)
            let moved = { (edge: DisplayDirection, limit: CGFloat) -> CGFloat in
                let value = rect[keyPath: edge.coordinate]
                return edges.contains(edge) ? value + delta : abs(value - limit) <= pin ? limit : value
            }
            let (start, end) = (moved(near, lower), moved(far, upper))
            let (fixedStart, fixedEnd) = (max(lower, min(upper - least, start)), min(max(lower + least, end), upper))
            let length = min(upper - lower, max(least, end - start))
            let interval = { (start: CGFloat, end: CGFloat) -> (origin: CGFloat, length: CGFloat) in (start, end - start) }
            return switch edges.intersection([near, far]) {
            case [near]: interval(max(lower, min(fixedEnd - least, start)), fixedEnd)
            case [far]: interval(fixedStart, min(upper, max(fixedStart + least, end)))
            default: (min(max(start, lower), upper - length), length)
            }
        }
        let (x, y) = (span(.horizontal, delta.dx, minimum.width), span(.vertical, delta.dy, minimum.height))
        return CGRect(x: x.origin, y: y.origin, width: x.length, height: y.length)
    }

    private static func rescaled(_ rect: CGRect, along axes: Set<LayoutAxis>, minimum: CGSize, in bounds: CGRect, _ length: (CGFloat) -> CGFloat) -> CGRect {
        axes.reduce(rect) { (rect: CGRect, axis: LayoutAxis) -> CGRect in
            let lanes = axis.lanes
            return rect.spanning(
                min(bounds.size[keyPath: lanes.length], max(minimum[keyPath: lanes.length], length(rect.size[keyPath: lanes.length]))), along: axis, centeredOn: rect[keyPath: lanes.center])
        }.clamped(to: bounds)
    }

    private static func pinnedAlignment(of rect: CGRect, along axis: LayoutAxis, in bounds: CGRect, threshold: Double) -> CGFloat {
        let pinned = { (edge: DisplayDirection) in abs(rect[keyPath: edge.coordinate] - bounds[keyPath: edge.coordinate]) <= threshold }
        return switch (pinned(axis.lanes.edges.near), pinned(axis.lanes.edges.far)) {
        case (true, false): 0
        case (false, true): 1
        case (true, true), (false, false): 0.5
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DisplayDirection {
    fileprivate var coordinate: KeyPath<CGRect, CGFloat> {
        switch self {
        case .left: \.minX
        case .right: \.maxX
        case .up: \.minY
        case .down: \.maxY
        }
    }

    package func displacement(_ distance: Double) -> CGVector { CGVector(dx: Double(step.dx) * distance, dy: Double(step.dy) * distance) }
}

extension CGRect {
    fileprivate func spanning(_ length: CGFloat, along axis: LayoutAxis, centeredOn center: CGFloat) -> CGRect {
        switch axis {
        case .horizontal: CGRect(x: center - length / 2, y: minY, width: length, height: height)
        case .vertical: CGRect(x: minX, y: center - length / 2, width: width, height: length)
        }
    }
}
