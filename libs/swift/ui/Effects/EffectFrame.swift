public import CoreGraphics
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EffectFrame: Editable, Equatable, Sendable {
    public var bounds: CGRect
    public var context: EffectContext = .idle
    public var budget: EffectBudget = .full
    public var canvas: CGRect? = nil
    @Init(.ignore) internal var window: CGPoint? = nil
    @Init(.ignore) internal var grids: FieldGrids? = nil
    @Init(.ignore) internal var survey: EffectSurvey? = nil
}

@MemberwiseInit(.public) public struct EffectTextures: Editable, Sendable {
    public var source: (any MTLTexture)? = nil
    public var destination: any MTLTexture
    public var session: ComputeEffectSession
    @Init(.ignore) internal var limit: EffectLimit? = nil
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectFrame {
    public init(size: CGSize, context: EffectContext = .idle, budget: EffectBudget = .full) { self.init(bounds: CGRect(origin: .zero, size: size), context: context, budget: budget) }

    public init(covering texture: any MTLTexture, showing size: CGSize? = nil, layer: CGRect? = nil, context: EffectContext = .idle, budget: EffectBudget = .full) {
        let context = context.with { shown in shown.pixelLength = size.map { size in size.width / CGFloat(texture.width) } ?? shown.pixelLength }
        let whole = CGRect(origin: .zero, size: context.size(of: texture))
        self.init(bounds: layer ?? whole, context: context, budget: budget, canvas: whole)
    }

    public func points(_ length: EffectLength) -> Double { length.points + length.share * Double(min(bounds.width, bounds.height)) }

    public func reads(passes: Int = 1) -> Int {
        let drawn = canvas.map(bounds.intersection) ?? bounds
        let pixels = Double(max(1, drawn.width * drawn.height / (context.pixelLength * context.pixelLength)))
        let share = Double(budget.readsPerFrame) / (pixels * Double(max(1, passes)))
        let range = EffectBudget.readsPerPixel
        return Int(min(max(share, Double(range.lowerBound)), Double(range.upperBound)))
    }

    @safe internal func refusal<Record: BitwiseCopyable>(of record: Record, by fits: (UnsafePointer<Record>, UInt32, UInt32, UnsafeMutablePointer<scheduling_refusal>?) -> Bool) -> RenderingError? {
        func pixels(_ points: CGFloat) -> UInt32 { UInt32(min(max((points / context.pixelLength).rounded(.up), 1), CGFloat(UInt32.max))) }
        var refusal = unsafe scheduling_refusal()
        let isDrawable = withUnsafePointer(to: record) { record in unsafe fits(record, pixels(bounds.width), pixels(bounds.height), &refusal) }
        return unsafe isDrawable ? nil : RenderingError(refusal)
    }

    // --- [PARTS]

    private func texels(_ width: CGFloat, _ height: CGFloat) -> SIMD2<Int> { SIMD2(Int((width / context.pixelLength).rounded()), Int((height / context.pixelLength).rounded())) }

    public var pixels: SIMD2<Int> { texels(bounds.width, bounds.height) }

    public var part: (origin: shading_kernel_origin, whole: shading_kernel_origin)? {
        let drawn = canvas ?? bounds
        let (first, shown, whole) = (texels(drawn.minX - bounds.minX, drawn.minY - bounds.minY), texels(drawn.width, drawn.height), pixels)
        let end: SIMD2<Int> = first &+ shown
        let lies = first.min() >= 0 && all(end .<= whole)
        return lies && shown != whole ? (shading_kernel_origin(first), shading_kernel_origin(whole)) : nil
    }

    internal var layer: MTLRegion? {
        let drawn = canvas ?? bounds
        let (first, shown, whole) = (texels(bounds.minX - drawn.minX, bounds.minY - drawn.minY), texels(drawn.width, drawn.height), pixels)
        let end: SIMD2<Int> = first &+ whole
        let lies = first.min() >= 0 && whole.min() > 0 && all(end .<= shown)
        return lies && shown != whole ? MTLRegionMake2D(first.x, first.y, whole.x, whole.y) : nil
    }

    internal func part(_ window: PictureWindows.Window) -> Self {
        let pixel = context.pixelLength
        return with { frame in
            frame.bounds = bounds.offsetBy(dx: -CGFloat(window.origin.x) * pixel, dy: -CGFloat(window.origin.y) * pixel)
            frame.canvas = CGRect(x: 0, y: 0, width: CGFloat(window.size.x) * pixel, height: CGFloat(window.size.y) * pixel)
        }
    }

    internal func size(of picture: any MTLTexture) -> CGSize { part == nil ? context.size(of: picture) : bounds.size }

    internal var margin: SIMD4<Float> {
        let whole = canvas ?? bounds
        return SIMD4(Float(bounds.minX - whole.minX), Float(bounds.minY - whole.minY), Float(whole.maxX - bounds.maxX), Float(whole.maxY - bounds.maxY))
    }

    internal func viewed(in view: CGRect, showing layer: CGRect?, over canvas: CGRect? = nil, reading grids: FieldGrids? = nil) -> Self {
        var frame = self
        (frame.bounds, frame.canvas) = (layer.map { layer in layer.offsetBy(dx: view.minX, dy: view.minY) } ?? view, canvas ?? view)
        (frame.window, frame.grids) = (layer == nil ? nil : view.origin, grids)
        return frame
    }

    public func at(_ time: Double) -> Self { with { frame in frame.context.time = time } }

    internal func laid(_ texture: any MTLTexture) -> Field {
        let margin = margin
        return .laid(texture, over: bounds.size.extent + margin.lowHalf + margin.highHalf, from: -margin.lowHalf)
    }
}

extension EffectTextures {
    internal func content() throws(RenderingError) -> any MTLTexture {
        switch source {
        case let source?: source
        case nil: throw .unmet(.requiredInput)
        }
    }

    internal func lit(
        in encoding: shading_color_encoding, of frame: EffectFrame, label: String, into graph: inout PassGraph,
        _ draw: (_ light: (any MTLTexture)?, _ picture: any MTLTexture, inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) {
        let light = try source.map { _ throws(RenderingError) in try working(in: encoding, of: frame, into: &graph).picture }
        let picture = try graph.effectTexture(like: destination, format: .rgba16Float, label: label, usage: [.shaderRead, .shaderWrite, .renderTarget])
        try draw(light, picture, &graph)
        try present(picture, as: shading_color_pixel(encoding: encoding, alpha: .premultiplied), in: frame, into: &graph)
    }
}

// --- [TEXTURES]

extension MTLTexture {
    func requireExtent(of textures: [any MTLTexture]) throws(RenderingError) {
        try RenderingError.require(textures.allSatisfy { texture in texture.width == width && texture.height == height }, .matchingExtent)
    }

    func requireFormat(in formats: [MTLPixelFormat]) throws(RenderingError) { try RenderingError.require(formats.contains(pixelFormat), .pixelFormat(pixelFormat)) }
}

extension PassGraph {
    mutating func effectTexture(
        like texture: any MTLTexture, size: SIMD2<Int>? = nil, format: MTLPixelFormat? = nil, label: String, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format ?? texture.pixelFormat, width: size?.x ?? texture.width, height: size?.y ?? texture.height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .private
        return try self.texture(descriptor, label: label)
    }

    mutating func transferEffect(_ source: any MTLTexture, into destination: any MTLTexture, context: EffectContext) throws(RenderingError) {
        let encoding = shading_color_pixel(space: context.destination)
        let color = source.pixelFormat == destination.pixelFormat ? nil : ImagePresentation.ColorMapping(from: encoding, to: encoding)
        let overlaps = source !== destination && StorageIdentity.overlaps(source, destination)
        let intermediate = try overlaps ? effectTexture(like: source, label: "Effects.Transfer") : nil
        let staged = try intermediate.map { texture throws(RenderingError) in try ImagePresentation.copy(source, into: texture) } ?? []
        let copied = try source === destination ? [] : ImagePresentation.copy(intermediate ?? source, into: destination, color: color)
        try encode(staged + copied)
    }
}
