public import Containers
public import CoreGraphics
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
internal import Rendering
internal import SchedulingLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EffectFrame: Editable, Equatable, Sendable {
    struct Share: Equatable, Sendable {
        var value = 1.0
        var isSpatial = false
    }

    public var bounds: CGRect
    public var context: EffectContext = .idle
    public var budget: EffectBudget = .full
    public var canvas: CGRect? = nil
    @Init(.ignore) var raster: SIMD2<Int>? = nil
    @Init(.ignore) var window: CGPoint? = nil
    @Init(.ignore) var grids: FieldGrids? = nil
    @Init(.ignore) var survey: EffectSurvey? = nil
    @Init(.ignore) var share = Share()
}

extension EffectFrame {
    public init(size: CGSize, context: EffectContext = .idle, budget: EffectBudget = .full) { self.init(bounds: CGRect(origin: .zero, size: size), context: context, budget: budget) }

    public init(covering texture: any MTLTexture, showing size: CGSize? = nil, layer: CGRect? = nil, context: EffectContext = .idle, budget: EffectBudget = .full) {
        let whole = CGRect(origin: .zero, size: size ?? context.size(of: texture))
        self.init(bounds: layer ?? whole, context: context, budget: budget, canvas: whole)
        raster = SIMD2(texture.width, texture.height)
    }

    init(bounds: CGRect, context: EffectContext, budget: EffectBudget = .full, raster: SIMD2<Int>?) {
        self.init(bounds: bounds, context: context, budget: budget)
        self.raster = raster
    }

    public var pixelSize: CGSize {
        let (display, size) = (context.pixelLength, (canvas ?? bounds).size)
        func pitch(_ length: CGFloat, _ count: Int) -> CGFloat { count > 0 ? display * CGFloat(count) == length ? display : length / CGFloat(count) : 0 }
        return raster.map { pixels in CGSize(width: pitch(size.width, pixels.x), height: pitch(size.height, pixels.y)) } ?? CGSize(width: display, height: display)
    }

    public var pixels: SIMD2<Int> { placement.map { x, y, _ in SIMD2(x.count, y.count) } ?? .zero }

    public var part: (origin: shading_kernel_origin, whole: shading_kernel_origin)? {
        placement.flatMap { x, y, drawn in
            let whole = SIMD2(x.count, y.count)
            let covers = x.lowerBound <= 0 && y.lowerBound <= 0 && x.upperBound >= drawn.x && y.upperBound >= drawn.y
            return covers && drawn != whole ? (shading_kernel_origin(SIMD2(-x.lowerBound, -y.lowerBound)), shading_kernel_origin(whole)) : nil
        }
    }

    var pixelSpan: CGFloat {
        let pitch = pixelSize
        return max(pitch.width, pitch.height)
    }
    var shortSide: Double { Double(max(pixelSpan, min(bounds.width, bounds.height))) }
    var readable: CGSize? { window.flatMap { _ in canvas?.size } }
    var texel: packed_float2 { packed_float2(pixelSize) }
    var isMeasured: Bool { placement != nil }
    var layer: MTLRegion? {
        placement.flatMap { x, y, drawn in
            let fits = x.lowerBound >= 0 && y.lowerBound >= 0 && x.upperBound <= drawn.x && y.upperBound <= drawn.y
            return fits && drawn != SIMD2(x.count, y.count) ? MTLRegionMake2D(x.lowerBound, y.lowerBound, x.count, y.count) : nil
        }
    }

    var margin: SIMD4<Float> {
        let whole = canvas ?? bounds
        return SIMD4(Float(bounds.minX - whole.minX), Float(bounds.minY - whole.minY), Float(whole.maxX - bounds.maxX), Float(whole.maxY - bounds.maxY))
    }

    private var placement: (x: Range<Int>, y: Range<Int>, drawn: SIMD2<Int>)? {
        let (whole, pitch) = (canvas ?? bounds, pixelSize)
        func texels(_ first: CGFloat, _ length: CGFloat, _ span: CGFloat, _ step: CGFloat, _ count: Int?) -> (range: Range<Int>, count: Int)? {
            let pixels = count ?? Int(exactly: (span / step).rounded())
            let last = first + length
            let end = last == span ? pixels : Int(exactly: (last / step).rounded())
            let valid = span.isFinite && span > 0 && step.isFinite && step > 0 && length > 0
            return switch (Int32(exactly: (first / step).rounded()), end.flatMap(Int32.init(exactly:)), pixels) {
            case (let start?, let end?, let count?) where valid && end > start && count > 0 && count <= Int(Int32.max): (Int(start)..<Int(end), count)
            case (_, _, _): nil
            }
        }
        return
            if let x = texels(bounds.origin.x - whole.origin.x, bounds.size.width, whole.size.width, pitch.width, raster?.x),
            let y = texels(bounds.origin.y - whole.origin.y, bounds.size.height, whole.size.height, pitch.height, raster?.y)
        { (x.range, y.range, SIMD2(x.count, y.count)) } else { nil }
    }

    public func points(_ length: EffectLength) -> Double { length.points + length.share * Double(min(bounds.width, bounds.height)) }
    public func at(_ time: Double) -> Self { with { frame in frame.context.time = time } }

    public func reads(passes: Int = 1) -> Int {
        let count =
            placement.map { x, y, drawn -> Int in
                let width = x.clamped(to: 0..<drawn.x).count
                let height = y.clamped(to: 0..<drawn.y).count
                return width * height
            } ?? 0
        return (budget.readsPerFrame / max(1, count) / max(1, passes))[within: budget.readsPerPixel]
    }

    func pixels(_ length: EffectLength) -> Double {
        let pitch = pixelSize
        return points(length) / Double(min(pitch.width, pitch.height))
    }
    func share(of length: EffectLength?) -> Float? { length.map { length in Float(points(length) / shortSide) } }
    func placing(_ part: CGRect) -> Self { with { frame in frame.bounds = part.offsetBy(dx: bounds.minX, dy: bounds.minY) } }
    func over(_ canvas: CGRect) -> Self { with { frame in frame.canvas = canvas } }
    func sharing(_ mix: Varying, taken: Bool) -> Self { with { frame in frame.share = taken ? Share(value: share.value * mix.value, isSpatial: share.isSpatial || mix.control != nil) : Share() } }
    func sharing(_ taken: EffectShare) -> Self { with { frame in frame.share = Share(value: taken.value, isSpatial: taken.picture != nil) } }

    func texels(covering size: CGSize) throws(RenderingError) -> SIMD2<Int> {
        let (whole, pitch) = ((canvas ?? bounds).size, pixelSize)
        func count(_ length: CGFloat, across span: CGFloat, at pitch: CGFloat, pixels: Int?) throws(RenderingError) -> Int {
            try RenderingError.require(length > 0 && length.isFinite && pitch > 0 && pitch.isFinite, .parameters)
            let count = (length == span ? pixels : nil) ?? Int(exactly: (length / pitch).rounded(.up))
            return switch count {
            case let count? where count > 0: count
            default: throw .unmet(.parameters)
            }
        }
        return try SIMD2(count(size.width, across: whole.width, at: pitch.width, pixels: raster?.x), count(size.height, across: whole.height, at: pitch.height, pixels: raster?.y))
    }

    @safe func refusal<Record: BitwiseCopyable>(of record: Record, by fits: (UnsafePointer<Record>, packed_float2, packed_float2, UnsafeMutablePointer<scheduling_refusal>?) -> Bool) -> RenderingError?
    {
        var refusal = unsafe scheduling_refusal()
        let accepted = !isMeasured || withUnsafePointer(to: record) { record in unsafe fits(record, packed_float2(bounds.size), texel, &refusal) }
        return unsafe accepted ? nil : RenderingError(refusal)
    }

    func part(_ window: PictureWindows.Window) -> Self {
        let pixel = pixelSize
        return with { frame in
            frame.bounds = bounds.offsetBy(dx: -CGFloat(window.origin.x) * pixel.width, dy: -CGFloat(window.origin.y) * pixel.height)
            frame.canvas = CGRect(x: 0, y: 0, width: CGFloat(window.size.x) * pixel.width, height: CGFloat(window.size.y) * pixel.height)
            frame.raster = window.size
        }
    }

    func pixels(of source: (any MTLTexture)?) -> SIMD2<Int> { part == nil ? source?.extent ?? pixels : pixels }

    func size(of picture: any MTLTexture) -> CGSize {
        let pitch = pixelSize
        return part == nil ? CGSize(width: CGFloat(picture.width) * pitch.width, height: CGFloat(picture.height) * pitch.height) : bounds.size
    }

    func viewed(in view: CGRect, showing layer: CGRect?, over canvas: CGRect? = nil, reading grids: FieldGrids? = nil) -> Self {
        with { frame in
            (frame.bounds, frame.canvas) = (layer.map { layer in layer.offsetBy(dx: view.minX, dy: view.minY) } ?? view, canvas ?? view)
            (frame.window, frame.grids) = (layer == nil ? nil : view.origin, grids)
        }
    }

    func laid(_ texture: any MTLTexture) -> Field {
        let margin = margin
        return .laid(texture, over: bounds.size.extent + margin.lowHalf + margin.highHalf, from: -margin.lowHalf)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension packed_float2 { init(_ size: CGSize) { self.init(x: Float(size.width), y: Float(size.height)) } }
