internal import Algorithms
internal import Encoding
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct PictureWindows: Equatable, Sendable {
    public struct Reach: Equatable, Sendable {
        public static let zero = Self(margin: .zero)
        public static let whole = Self(margin: nil)

        public let margin: SIMD2<Int>?
        public let step: Int

        public init(margin: SIMD2<Int>?, step: Int = 1) {
            self.margin = margin.flatMap { $0.min() >= 0 ? $0 : nil }
            self.step = self.margin == nil ? 1 : max(step, 1)
        }

        public static func + (first: Self, second: Self) -> Self {
            switch (first.margin, second.margin) {
            case (let margin?, let extra?) where all(margin .<= (SIMD2(repeating: Int.max) &- extra)):
                let multiple = Int128(first.step / first.step.greatestCommonDivisor(with: second.step)) * Int128(second.step)
                return Int(exactly: multiple).map { step in Self(margin: margin &+ extra, step: step) } ?? .whole
            default: return .whole
            }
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
        public var place: MTLOrigin { MTLOrigin(x: shownStart.x, y: shownStart.y, z: 0) }

        public func halved(_ times: Int) -> Self {
            let shift = PictureWindows.shift(by: times)
            return Self(start: start &>> shift, end: PictureWindows.halved(end, by: times), shownStart: shownStart &>> shift, shownEnd: PictureWindows.halved(shownEnd, by: times))
        }
    }

    public static let side = 4_096
    public static let atOnce = 4 * side * side

    public let size: SIMD2<Int>
    private let margin: SIMD2<Int>
    private let cell: SIMD2<Int>

    public init(over size: SIMD2<Int>, reading reach: Reach, side: Int = Self.side) throws(RenderingError) {
        let margin = try RenderingError.require(reach.margin, or: .refused(.init(.unsupported, stating: "A pass reads the whole picture, so no part of it can be drawn alone")))
        try RenderingError.require(size.min() > 0, .region)
        self.init(over: size, beside: margin, step: reach.step, side: side)
        try RenderingError.require(cell.min() > 0, .capacity(Int(clamping: 2 * Int128(self.margin.max()) + Int128(reach.step)), limit: side))
    }

    public init<Failure: Error>(dividing size: SIMD2<Int>, above pixels: Int = Self.atOnce, side: Int = Self.side, reading read: () throws(Failure) -> Reach) throws(Failure) {
        let reach = try size.min() > 0 && Int128(size.x) * Int128(size.y) > Int128(pixels) ? read() : .whole
        let padding = reach.margin.map { Self.padding($0.max(), step: reach.step) } ?? 0
        let length = max(side, Int(clamping: 3 * padding + Int128(reach.step)))
        switch reach.margin {
        case let margin? where size.max() > length: self.init(over: size, beside: margin, step: reach.step, side: length)
        case .some, nil: self.init(over: size, beside: .zero, step: 1, side: max(size.max(), 1))
        }
    }

    private static func padding(_ margin: Int, step: Int) -> Int128 { (Int128(margin) + Int128(step) - 1) / Int128(step) * Int128(step) }

    private init(over size: SIMD2<Int>, beside margin: SIMD2<Int>, step: Int, side: Int) {
        func axis(_ extent: Int, _ margin: Int) -> (padding: Int, length: Int) {
            let padding = Self.padding(margin, step: step)
            let room = max(0, Int128(side) - 2 * padding)
            return room < step && extent <= side ? (0, max(1, extent)) : (Int(clamping: padding), Int(room / Int128(step)) * step)
        }
        let x = axis(size.x, margin.x)
        let y = axis(size.y, margin.y)
        (self.size, self.margin, cell) = (size, SIMD2(x.padding, y.padding), SIMD2(x.length, y.length))
    }

    public var whole: shading_kernel_origin { shading_kernel_origin(size) }
    public var isWhole: Bool { all(cell .>= size) }

    public func windows(covering area: MTLRegion? = nil) -> [Window] {
        let bounds = pointwiseMax(size, .zero)
        func clipped(_ point: SIMD2<Int>) -> SIMD2<Int> { pointwiseMin(pointwiseMax(point, .zero), bounds) }
        let start = area.map { clipped(SIMD2($0.origin.x, $0.origin.y)) } ?? .zero
        let end =
            area.map { area in
                let x = Int128(area.origin.x) + Int128(area.size.width)
                let y = Int128(area.origin.y) + Int128(area.size.height)
                return clipped(SIMD2(Int(clamping: x), Int(clamping: y)))
            } ?? bounds
        func cells(_ axis: Int) -> Range<Int> { start[axis] < end[axis] ? (start[axis] / cell[axis])..<((end[axis] - 1) / cell[axis] + 1) : 0..<0 }
        func distance(_ window: Window) -> Int128 {
            let offset = (window.shownEnd &- start) &- (end &- window.shownStart)
            let (x, y) = (Int128(offset.x), Int128(offset.y))
            return x * x + y * y
        }
        let (rows, columns) = (cells(1), cells(0))
        let count = Int128(rows.count) * Int128(columns.count)
        return count <= Int128(Int.max / MemoryLayout<Window>.stride)
            ? product(rows, columns).lazy.map { row, column in window(at: SIMD2(column, row)) }.sorted { near, far in distance(near) < distance(far) } : []
    }

    package static func halvings(of size: SIMD2<Int>, fitting side: Int = Self.side / 2) -> Int { max(1, Int.bitWidth - ((max(1, size.max()) - 1) / max(side, 1)).leadingZeroBitCount) }

    package static func halved(_ size: SIMD2<Int>, by times: Int) -> SIMD2<Int> { ((size &- 1) &>> shift(by: times)) &+ 1 }

    private static func shift(by times: Int) -> SIMD2<Int> { SIMD2(repeating: min(max(0, times), Int.bitWidth - 1)) }

    private func window(at place: SIMD2<Int>) -> Window {
        let shown = place &* cell
        let end = shown &+ pointwiseMin(cell, size &- shown)
        let past = end &+ pointwiseMin(margin, size &- end)
        return Window(start: pointwiseMax(shown &- margin, .zero), end: past, shownStart: shown, shownEnd: end)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Int { func greatestCommonDivisor(with other: Self) -> Self { other == 0 ? self : other.greatestCommonDivisor(with: self % other) } }

extension MTLRegion { fileprivate init(_ start: SIMD2<Int>, _ end: SIMD2<Int>) { self = MTLRegionMake2D(start.x, start.y, end.x - start.x, end.y - start.y) } }

extension shading_kernel_origin { package init(_ place: SIMD2<Int>) { self.init(x: UInt32(clamping: place.x), y: UInt32(clamping: place.y)) } }
