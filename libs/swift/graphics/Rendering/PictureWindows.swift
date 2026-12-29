internal import Algorithms
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct PictureWindows: Equatable, Sendable {
    public static let side = 4_096
    public static let atOnce = 4 * side * side

    public struct Reach: Equatable, Sendable {
        public static let zero = Self(margin: .zero)
        public static let whole = Self(margin: nil)

        public let margin: SIMD2<Int>?
        public let step: Int

        public init(margin: SIMD2<Int>?, step: Int = 1) { (self.margin, self.step) = (margin, max(step, 1)) }

        public static func + (first: Self, second: Self) -> Self {
            Self(margin: first.margin.flatMap { margin in second.margin.map { more in margin &+ more } }, step: first.step / first.step.greatestCommonDivisor(with: second.step) * second.step)
        }
    }

    public struct Window: Equatable, Sendable {
        let start: SIMD2<Int>
        let end: SIMD2<Int>
        let shownStart: SIMD2<Int>
        let shownEnd: SIMD2<Int>

        public var origin: shading_kernel_origin { shading_kernel_origin(start) }
        public var size: SIMD2<Int> { end &- start }
        public var drawn: MTLRegion { MTLRegion(start, end) }
        public var shown: MTLRegion { MTLRegion(shownStart &- start, shownEnd &- start) }
        public var place: MTLOrigin { MTLRegion(shownStart, shownEnd).origin }

        public func halved(_ times: Int) -> Self {
            let (shift, past) = (SIMD2(repeating: times), SIMD2(repeating: (1 << times) - 1))
            return Self(start: start &>> shift, end: (end &+ past) &>> shift, shownStart: shownStart &>> shift, shownEnd: (shownEnd &+ past) &>> shift)
        }
    }

    public let size: SIMD2<Int>
    private let margin: SIMD2<Int>
    private let step: SIMD2<Int>
    private let cell: SIMD2<Int>

    public var whole: shading_kernel_origin { shading_kernel_origin(size) }

    private init(over size: SIMD2<Int>, beside margin: SIMD2<Int>, step: Int, side: Int) {
        (self.size, self.margin, self.step) = (size, margin, SIMD2(repeating: step))
        cell = (SIMD2(repeating: side) &- 2 &* (margin &+ step &- 1)) / self.step &* self.step
    }

    public init(over size: SIMD2<Int>, reading reach: Reach, side: Int = Self.side) throws(RenderingError) {
        switch reach.margin {
        case nil: throw .refused(.init(.unsupported, stating: "A pass reads the whole picture, so no part of it can be drawn alone"))
        case let margin?:
            self.init(over: size, beside: margin, step: reach.step, side: side)
            try RenderingError.require(size.min() > 0, .region)
            try RenderingError.require(cell.min() > 0, .capacity(2 * (margin.max() + reach.step - 1) + reach.step, limit: side))
        }
    }

    public init<Failure: Error>(dividing size: SIMD2<Int>, above pixels: Int = Self.atOnce, side: Int = Self.side, reading read: () throws(Failure) -> Reach) throws(Failure) {
        let reach = try size.x * size.y > pixels ? read() : .whole
        let beside = reach.margin.map { margin in 2 * (margin.max() + reach.step - 1) } ?? 0
        let side = max(side, beside + beside / 2 + reach.step)
        switch reach.margin {
        case let margin? where size.max() > side: self.init(over: size, beside: margin, step: reach.step, side: side)
        case .some, nil: self.init(over: size, beside: .zero, step: 1, side: max(size.max(), 1))
        }
    }

    public var isWhole: Bool { all(cell .>= size) }

    package static func halvings(of size: SIMD2<Int>, fitting side: Int = Self.side / 2) -> Int { max(1, Int.bitWidth - ((max(1, size.max()) - 1) / max(side, 1)).leadingZeroBitCount) }

    // --- [PLACES]

    public func windows(covering area: MTLRegion? = nil) -> [Window] {
        let start = pointwiseMin(pointwiseMax(area.map { area in SIMD2(area.origin.x, area.origin.y) } ?? .zero, .zero), size)
        let end = pointwiseMin(area.map { area in SIMD2(area.origin.x + area.size.width, area.origin.y + area.size.height) } ?? size, size)
        let first = start / cell
        let last = all(end .> start) ? (end &+ cell &- 1) / cell : first
        let places = product(first.y..<last.y, first.x..<last.x).map { row, column in window(at: SIMD2(column, row)) }
        func distance(_ window: Window) -> Int {
            let away = window.shownStart &+ window.shownEnd &- start &- end
            return away.x * away.x + away.y * away.y
        }
        return places.sorted { nearer, farther in distance(nearer) < distance(farther) }
    }

    private func window(at place: SIMD2<Int>) -> Window {
        let shown = place &* cell
        let end = pointwiseMin(shown &+ cell, size)
        return Window(start: pointwiseMax(shown &- margin, .zero) / step &* step, end: pointwiseMin((end &+ margin &+ step &- 1) / step &* step, size), shownStart: shown, shownEnd: end)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Int { func greatestCommonDivisor(with other: Self) -> Self { other == 0 ? self : other.greatestCommonDivisor(with: self % other) } }

extension MTLRegion { fileprivate init(_ start: SIMD2<Int>, _ end: SIMD2<Int>) { self = MTLRegionMake2D(start.x, start.y, end.x - start.x, end.y - start.y) } }

extension shading_kernel_origin { package init(_ place: SIMD2<Int>) { self.init(x: UInt32(clamping: place.x), y: UInt32(clamping: place.y)) } }
