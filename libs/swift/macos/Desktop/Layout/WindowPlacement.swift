internal import Algorithms
public import CoreGraphics
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayoutAxis: String, Hashable, Codable, Sendable {
    // --- [CASES]

    case horizontal
    case vertical

    // --- [GEOMETRY]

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
}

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

public enum CustomAnchor: String, Hashable, Codable, Sendable, CaseIterable {
    // --- [CASES]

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

    // --- [GEOMETRY]

    package var traits: (unit: CGPoint, centered: Bool) {
        switch self {
        case .topLeading: (.zero, false)
        case .top: (CGPoint(x: 0.5, y: 0), false)
        case .topTrailing: (CGPoint(x: 1, y: 0), false)
        case .leading: (CGPoint(x: 0, y: 0.5), false)
        case .center: (CGPoint(x: 0.5, y: 0.5), true)
        case .trailing: (CGPoint(x: 1, y: 0.5), false)
        case .bottomLeading: (CGPoint(x: 0, y: 1), false)
        case .bottom: (CGPoint(x: 0.5, y: 1), false)
        case .bottomTrailing: (CGPoint(x: 1, y: 1), false)
        case .macOSCenter: (CGPoint(x: 0.5, y: 0.25), true)
        }
    }

    fileprivate func frame(_ size: CGSize, in bounds: CGRect, centerGap: Double) -> CGRect {
        let (unit, centered) = traits
        return WindowPlacement.aligned(size, at: CGPoint(x: bounds.minX + bounds.width * unit.x, y: bounds.minY + bounds.height * unit.y), alignment: unit, in: bounds, gap: centered ? centerGap : 0)
    }
}

public enum MeasurementUnit: String, Hashable, Codable, Sendable {
    // --- [CASES]

    case points
    case percentage

    // --- [GEOMETRY]

    fileprivate func measure(_ value: CGFloat, along extent: CGFloat) -> CGFloat {
        switch self {
        case .points: value
        case .percentage: extent * (value / 100)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

@TaggedCodable public enum CustomSizeMode: Hashable, Sendable {
    case fixed(size: CGSize)
    case preserve
    case initial
}

@TaggedCodable public enum CustomPositionMode: Hashable, Sendable {
    case anchor(anchor: CustomAnchor)
    case coordinates(point: CGPoint)
}

public struct CustomPlacement: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let unit: MeasurementUnit
    public let sizeMode: CustomSizeMode
    public let positionMode: CustomPositionMode

    // --- [INITIALIZATION]

    public init(positionMode: CustomPositionMode, sizeMode: CustomSizeMode = .preserve, unit: MeasurementUnit = .points) {
        (self.positionMode, self.sizeMode, self.unit) = (positionMode, sizeMode, unit)
    }

    // --- [GEOMETRY]

    fileprivate func frame(in bounds: CGRect, current: CGSize?, initial: CGSize?, centerGap: Double) -> CGRect? {
        let size: CGSize? =
            switch sizeMode {
            case .fixed(let measurement): CGSize(width: unit.measure(measurement.width, along: bounds.width), height: unit.measure(measurement.height, along: bounds.height))
            case .preserve: current
            case .initial: initial
            }
        return size.map { (size: CGSize) -> CGRect in
            switch positionMode {
            case .anchor(let anchor): anchor.frame(size, in: bounds, centerGap: centerGap)
            case .coordinates(let point):
                WindowPlacement.aligned(
                    size, at: CGPoint(x: bounds.minX + unit.measure(point.x, along: bounds.width), y: bounds.minY + unit.measure(point.y, along: bounds.height)), alignment: .zero, in: bounds)
            }
        }
    }
}

@TaggedCodable public enum WindowAction: Hashable, Sendable {
    // --- [CASES]

    case region(rect: CGRect)
    case aligned(size: CGSize, at: CGPoint, alignment: CGPoint)
    case custom(placement: CustomPlacement)
    case reasonableSize
    case maximizeAxis(axis: LayoutAxis)
    case move(delta: CGVector)
    case resize(edges: Set<DisplayDirection>, delta: CGVector, pinThreshold: Double)
    case adjustSize(axis: LayoutAxis, delta: Double, pinThreshold: Double)
    case scale(axes: Set<LayoutAxis>, factor: Double, minimum: CGSize?)
    case proportional(from: CGRect, to: CGRect)
    case fill(avoiding: [CGRect])

    // --- [RESIZE]

    public static func resize(edge: DisplayDirection, delta: Double, pinThreshold: Double) -> Self { .resize(edges: [edge], delta: edge.displacement(delta), pinThreshold: pinThreshold) }

    // --- [CODING]

    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case rect
        case size
        case at
        case alignment
        case placement
        case axis
        case axes
        case delta
        case pinThreshold
        case edges
        case factor
        case minimum
        case from
        case to
        case avoiding
        case width
        case height
        case anchor
        case mode
        case minWidth
        case minHeight
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        let tag = try fields.decodeField(forKey: .tag, as: String.self)
        self = try DecodingError.converting(at: decoder.codingPath) {
            switch tag {
            case "region", "snapRegion": try .region(rect: fields.decode(CGRect.self, forKey: .rect))
            case "aligned": try .aligned(size: fields.decode(CGSize.self, forKey: .size), at: fields.decode(CGPoint.self, forKey: .at), alignment: fields.decode(CGPoint.self, forKey: .alignment))
            case "custom": try .custom(placement: fields.decode(CustomPlacement.self, forKey: .placement))
            case "sized":
                try .custom(
                    placement: CustomPlacement(
                        positionMode: .anchor(anchor: fields.decode(CustomAnchor.self, forKey: .anchor)),
                        sizeMode: .fixed(size: CGSize(width: fields.decode(Double.self, forKey: .width), height: fields.decode(Double.self, forKey: .height)))))
            case "center":
                switch try fields.decode(String.self, forKey: .mode) {
                case "geometric": .custom(placement: CustomPlacement(positionMode: .anchor(anchor: .center)))
                case "macOS": .custom(placement: CustomPlacement(positionMode: .anchor(anchor: .macOSCenter)))
                default: throw DecodingError.dataCorruptedError(forKey: .mode, in: fields, debugDescription: "Unknown centering mode")
                }
            case "reasonableSize": .reasonableSize
            case "maximizeAxis": try .maximizeAxis(axis: fields.decode(LayoutAxis.self, forKey: .axis))
            case "move": try .move(delta: fields.decode(CGVector.self, forKey: .delta))
            case "resize":
                try .resize(
                    edges: fields.decode(Set<DisplayDirection>.self, forKey: .edges), delta: fields.decode(CGVector.self, forKey: .delta),
                    pinThreshold: fields.decode(Double.self, forKey: .pinThreshold))
            case "adjustSize":
                try .adjustSize(axis: fields.decode(LayoutAxis.self, forKey: .axis), delta: fields.decode(Double.self, forKey: .delta), pinThreshold: fields.decode(Double.self, forKey: .pinThreshold))
            case "scale":
                try .scale(
                    axes: fields.decode(Set<LayoutAxis>.self, forKey: .axes), factor: fields.decode(Double.self, forKey: .factor), minimum: fields.decodeIfPresent(CGSize.self, forKey: .minimum))
            case "scaleUniform":
                try .scale(
                    axes: [.horizontal, .vertical], factor: fields.decode(Double.self, forKey: .factor),
                    minimum: CGSize(width: fields.decode(Double.self, forKey: .minWidth), height: fields.decode(Double.self, forKey: .minHeight)))
            case "doubleAxis": try .scale(axes: [fields.decode(LayoutAxis.self, forKey: .axis)], factor: 2, minimum: nil)
            case "halveAxis": try .scale(axes: [fields.decode(LayoutAxis.self, forKey: .axis)], factor: 0.5, minimum: nil)
            case "proportional": try .proportional(from: fields.decode(CGRect.self, forKey: .from), to: fields.decode(CGRect.self, forKey: .to))
            case "fill": try .fill(avoiding: fields.decode([CGRect].self, forKey: .avoiding))
            default: throw DecodingError.dataCorruptedError(forKey: .tag, in: fields, debugDescription: "Unknown window action \(tag)")
            }
        }
    }
}

public struct WindowPlacement: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    private struct Anchor: Hashable, Codable, Sendable {
        let point: CGPoint
        let alignment: CGPoint
    }

    public let frame: CGRect
    public let bounds: CGRect
    private let anchor: Anchor?

    package init(frame: CGRect, bounds: CGRect, alignment: CGPoint = .zero, at point: CGPoint? = nil) {
        let reference = point ?? CGPoint(x: frame.minX + frame.width * alignment.x, y: frame.minY + frame.height * alignment.y)
        (self.frame, self.bounds, anchor) = (frame, bounds, alignment == .zero && point == nil ? nil : Anchor(point: reference, alignment: alignment))
    }

    package init(frame: CGRect, bounds: CGRect, preservingEdgesOf original: CGRect) {
        self.init(
            frame: frame, bounds: bounds,
            alignment: CGPoint(x: frame.maxX == original.maxX && frame.minX != original.minX ? 1 : 0, y: frame.maxY == original.maxY && frame.minY != original.minY ? 1 : 0))
    }

    // --- [CONSTANTS]

    public static let leftHalf = CGRect(x: 0, y: 0, width: 0.5, height: 1)
    public static let rightHalf = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
    public static let bottomHalf = CGRect(x: 0, y: 0.5, width: 1, height: 0.5)
    public static let maximize = CGRect(x: 0, y: 0, width: 1, height: 1)
    public static let leftThird = CGRect(x: 0, y: 0, width: 1.0 / 3, height: 1)
    public static let centerThird = CGRect(x: 1.0 / 3, y: 0, width: 1.0 / 3, height: 1)
    public static let rightThird = CGRect(x: 2.0 / 3, y: 0, width: 1.0 / 3, height: 1)
    public static let rightTwoThirds = CGRect(x: 1.0 / 3, y: 0, width: 2.0 / 3, height: 1)

    // --- [OPERATIONS]

    public static func gridRegion(columns: Int, rows: Int, column: Int, row: Int, columnSpan: Int = 1, rowSpan: Int = 1) -> CGRect {
        let cell = { (count: Int, index: Int, span: Int) -> (start: Double, length: Double) in
            let (count, start) = (max(1, count), min(max(0, index), max(1, count) - 1))
            return (Double(start) / Double(count), Double(min(max(1, span), count - start)) / Double(count))
        }
        let (x, y) = (cell(columns, column, columnSpan), cell(rows, row, rowSpan))
        return CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
    }

    public func frame(accepting size: CGSize) -> CGRect? {
        let alignment = anchor?.alignment ?? .zero
        let point = anchor?.point ?? frame.origin
        let x = point.x - size.width * alignment.x
        let y = point.y - size.height * alignment.y
        return switch (size.isPositiveFinite && bounds.isFiniteNonEmpty, size == frame.size) {
        case (false, _): nil
        case (true, true): frame
        case (true, false): CGRect(x: max(bounds.minX, min(x, bounds.maxX - size.width)), y: max(bounds.minY, min(y, bounds.maxY - size.height)), width: size.width, height: size.height)
        }
    }

    public struct SizingDefaults: Hashable, Sendable {
        public static let standard = Self()

        public let minimumSize: CGSize
        public let reasonableRatio: Double
        public let reasonableMaximum: CGSize

        public init(minimumSize: CGSize = CGSize(width: 100, height: 100), reasonableRatio: Double = 0.6, reasonableMaximum: CGSize = CGSize(width: 1025, height: 900)) {
            self.minimumSize = minimumSize
            self.reasonableRatio = min(max(0.1, reasonableRatio), 1)
            self.reasonableMaximum = reasonableMaximum
        }
    }

    public static func resolve(
        _ action: WindowAction, in bounds: CGRect, currentFrame: CGRect? = nil, initialFrame: CGRect? = nil, lastAppliedFrame: CGRect? = nil, padding: PaddingPolicy = .standard,
        minimumSize: CGSize = SizingDefaults.standard.minimumSize,
        reasonableSize: (ratio: Double, maximum: CGSize) = (SizingDefaults.standard.reasonableRatio, SizingDefaults.standard.reasonableMaximum)
    ) -> Self? {
        let place: WindowAction =
            switch action {
            case .proportional(let source, let target): .proportional(from: padding.outer.insetting(source), to: padding.outer.insetting(target))
            default: action
            }
        return resolve(
            place, inWorkArea: padding.outer.insetting(bounds), currentFrame: currentFrame, initialFrame: initialFrame, lastAppliedFrame: lastAppliedFrame, padding: padding, minimumSize: minimumSize,
            reasonableSize: reasonableSize)
    }

    package static func resolve(
        _ action: WindowAction, inWorkArea bounds: CGRect, currentFrame: CGRect? = nil, initialFrame: CGRect? = nil, lastAppliedFrame: CGRect? = nil, padding: PaddingPolicy = .standard,
        minimumSize: CGSize = SizingDefaults.standard.minimumSize,
        reasonableSize: (ratio: Double, maximum: CGSize) = (SizingDefaults.standard.reasonableRatio, SizingDefaults.standard.reasonableMaximum)
    ) -> Self? {
        let target: CGRect =
            switch action {
            case .proportional(_, let to): to
            case .region, .aligned, .custom, .reasonableSize, .maximizeAxis, .move, .resize, .adjustSize, .scale, .fill: bounds
            }
        let latest = [lastAppliedFrame, currentFrame].compacted().first(where: \.isFiniteNonEmpty)
        let gap = max(0, padding.windowGap)
        let centerGap = padding.skipInnerGapForCentering ? 0 : gap
        let frame: CGRect? =
            switch action {
            case .region(let unit):
                PaddingInsets(
                    top: unit.minY > 0 ? gap / 2 : 0, bottom: unit.maxY < 1 - CGFloat.ulpOfOne ? gap / 2 : 0, left: unit.minX > 0 ? gap / 2 : 0, right: unit.maxX < 1 - CGFloat.ulpOfOne ? gap / 2 : 0
                ).insetting(DisplayFrame.denormalizedRect(unit, within: target), minimumSize: CGSize(width: 1, height: 1))
            case .aligned(let size, let point, let alignment): aligned(size, at: point, alignment: alignment, in: target)
            case .custom(let placement): placement.frame(in: target, current: currentFrame?.size, initial: initialFrame?.size, centerGap: centerGap)
            case .reasonableSize:
                CustomAnchor.center.frame(
                    CGSize(width: min(target.width * reasonableSize.ratio, reasonableSize.maximum.width), height: min(target.height * reasonableSize.ratio, reasonableSize.maximum.height)), in: target,
                    centerGap: centerGap)
            case .maximizeAxis(let axis):
                currentFrame.map { current in
                    DisplayFrame.clampedRect(current.spanning(max(1, target.size[keyPath: axis.lanes.length] - gap), along: axis, centeredOn: target[keyPath: axis.lanes.center]), to: target)
                }
            case .move(let delta): latest.map { current in DisplayFrame.clampedRect(current.offsetBy(dx: delta.dx, dy: delta.dy), to: target) }
            case .resize(let edges, let delta, let pin): latest.map { current in resized(current, edges: edges, delta: delta, pin: pin, minimum: minimumSize, in: target) }
            case .adjustSize(let axis, let delta, let pin): latest.map { current in adjusted(current, along: axis, by: delta, pin: pin, minimum: minimumSize, in: target) }
            case .scale(let axes, let factor, let minimum): latest.map { current in rescaled(current, along: axes, minimum: minimum ?? minimumSize, in: target) { length in length * factor } }
            case .proportional(let source, _):
                currentFrame.flatMap { current in
                    source.isFiniteNonEmpty ? DisplayFrame.clampedRect(DisplayFrame.denormalizedRect(DisplayFrame.normalizedRect(current, within: source), within: target), to: target) : nil
                }
            case .fill(let obstacles): largestEmptyRect(in: target, avoiding: obstacles, gap: gap, minimum: minimumSize)
            }
        let alignment: CGPoint =
            switch action {
            case .aligned(_, _, let alignment): alignment
            case .custom(let placement):
                switch placement.positionMode {
                case .anchor(let anchor): anchor.traits.unit
                case .coordinates: .zero
                }
            case .reasonableSize: CustomAnchor.center.traits.unit
            case .maximizeAxis(let axis): CGPoint(x: axis == .horizontal ? 0.5 : 0, y: axis == .vertical ? 0.5 : 0)
            case .resize(let edges, _, _): CGPoint(x: edges.contains(.left) && !edges.contains(.right) ? 1 : 0, y: edges.contains(.up) && !edges.contains(.down) ? 1 : 0)
            case .adjustSize(let axis, _, let pin):
                CGPoint(
                    x: axis == .horizontal ? pinnedAlignment(along: axis, current: latest, in: target, threshold: pin) : 0,
                    y: axis == .vertical ? pinnedAlignment(along: axis, current: latest, in: target, threshold: pin) : 0)
            case .scale(let axes, _, _): CGPoint(x: axes.contains(.horizontal) ? 0.5 : 0, y: axes.contains(.vertical) ? 0.5 : 0)
            case .region, .move, .proportional, .fill: .zero
            }
        let point: CGPoint? =
            switch action {
            case .aligned(_, let point, _): point
            default: nil
            }
        return frame.flatMap { frame in frame.isFiniteNonEmpty && target.isFiniteNonEmpty ? Self(frame: frame, bounds: target, alignment: alignment, at: point) : nil }
    }

    fileprivate static func aligned(_ size: CGSize, at point: CGPoint, alignment: CGPoint, in bounds: CGRect, gap: Double = 0) -> CGRect {
        let fitted = CGSize(width: min(bounds.width, max(1, min(size.width, bounds.width) - gap)), height: min(bounds.height, max(1, min(size.height, bounds.height) - gap)))
        return DisplayFrame.clampedRect(CGRect(x: point.x - fitted.width * alignment.x, y: point.y - fitted.height * alignment.y, width: fitted.width, height: fitted.height), to: bounds)
    }

    private static func rescaled(_ rect: CGRect, along axes: Set<LayoutAxis>, minimum: CGSize, in bounds: CGRect, _ length: (CGFloat) -> CGFloat) -> CGRect {
        DisplayFrame.clampedRect(
            axes.reduce(rect) { (rect: CGRect, axis: LayoutAxis) -> CGRect in
                let lanes = axis.lanes
                return rect.spanning(
                    min(bounds.size[keyPath: lanes.length], max(minimum[keyPath: lanes.length], length(rect.size[keyPath: lanes.length]))), along: axis, centeredOn: rect[keyPath: lanes.center])
            }, to: bounds)
    }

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

    private static func adjusted(_ rect: CGRect, along axis: LayoutAxis, by delta: Double, pin: Double, minimum: CGSize, in bounds: CGRect) -> CGRect {
        let (near, far) = axis.lanes.edges
        return switch pinnedAlignment(along: axis, current: rect, in: bounds, threshold: pin) {
        case 0: resized(rect, edges: [far], delta: far.displacement(delta), pin: pin, minimum: minimum, in: bounds)
        case 1: resized(rect, edges: [near], delta: near.displacement(delta), pin: pin, minimum: minimum, in: bounds)
        default: rescaled(rect, along: [axis], minimum: minimum, in: bounds) { length in length + delta }
        }
    }

    private static func pinnedAlignment(along axis: LayoutAxis, current: CGRect?, in bounds: CGRect, threshold: Double) -> CGFloat {
        let (near, far) = axis.lanes.edges
        let pinned = { (edge: DisplayDirection) in current.map { abs($0[keyPath: edge.coordinate] - bounds[keyPath: edge.coordinate]) <= threshold } ?? false }
        return switch (pinned(near), pinned(far)) {
        case (true, false): 0
        case (false, true): 1
        case (true, true), (false, false): 0.5
        }
    }

    private static func largestEmptyRect(in bounds: CGRect, avoiding obstacles: [CGRect], gap: Double, minimum: CGSize) -> CGRect? {
        let clipped = obstacles.filter(\.isFiniteNonEmpty).map { obstacle in obstacle.insetBy(dx: -gap, dy: -gap).intersection(bounds) }.filter(\.isFiniteNonEmpty)
        let xs = Set([bounds.minX, bounds.maxX] + clipped.flatMap { rect in [rect.minX, rect.maxX] }).sorted()
        let ys = Set([bounds.minY, bounds.maxY] + clipped.flatMap { rect in [rect.minY, rect.maxY] }).sorted()
        let spans = clipped.map { rect in (start: xs.partitioningIndex { x in x >= rect.minX }, end: xs.partitioningIndex { x in x >= rect.maxX }, top: rect.minY, bottom: rect.maxY) }
        let rank = { (rect: CGRect) in (rect.width * rect.height, -rect.minX, -rect.maxX, -rect.minY, -rect.maxY) }
        return ys.adjacentPairs().reduce(into: (tops: Array(repeating: bounds.minY, count: xs.count - 1), best: CGRect?.none)) {
            (state: inout (tops: [CGFloat], best: CGRect?), row: (CGFloat, CGFloat)) in
            let (top, bottom) = row
            let changes = spans.lazy.filter { span in span.top < bottom && span.bottom > top }.reduce(into: Array(repeating: 0, count: xs.count)) {
                (changes: inout [Int], span: (start: Int, end: Int, top: CGFloat, bottom: CGFloat)) in
                changes[span.start] += 1
                changes[span.end] -= 1
            }
            state.tops = zip(state.tops, changes.dropLast().reductions(+)).map { previous, covering in covering == 0 ? previous : bottom }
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    fileprivate func spanning(_ length: CGFloat, along axis: LayoutAxis, centeredOn center: CGFloat) -> CGRect {
        switch axis {
        case .horizontal: CGRect(x: center - length / 2, y: minY, width: length, height: height)
        case .vertical: CGRect(x: minX, y: center - length / 2, width: width, height: length)
        }
    }
}
