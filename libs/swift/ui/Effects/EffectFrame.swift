public import CoreGraphics
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EffectFrame: Editable, Equatable, Sendable {
    public var bounds: CGRect
    public var context: EffectContext = .idle
    public var budget: EffectBudget = .full
    public var canvas: CGRect? = nil
    @Init(.ignore) internal var window: CGPoint? = nil
    @Init(.ignore) internal var grids: FieldGrids? = nil
}

@MemberwiseInit(.public) public struct EffectTextures: Editable, Sendable {
    public var source: (any MTLTexture)? = nil
    public var picture: (any MTLTexture)? = nil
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
        try present(picture, as: metal_pixel_encoding(encoding: encoding, alpha: .premultiplied), in: frame, into: &graph)
    }

    internal func standingIn(for made: any PictureSource) throws(RenderingError) -> any MTLTexture {
        switch picture {
        case let picture?: picture
        case nil:
            throw .refused(
                .init(
                    .missing, at: String(describing: type(of: made)),
                    stating: "SwiftUI alone draws this picture. State it as a CGImage, a file or a texture, or give its texture as EffectTextures.picture"))
        }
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
        like texture: any MTLTexture, format: MTLPixelFormat? = nil, label: String, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format ?? texture.pixelFormat, width: texture.width, height: texture.height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .private
        return try self.texture(descriptor, label: label)
    }

    mutating func transferEffect(_ source: any MTLTexture, into destination: any MTLTexture, context: EffectContext) throws(RenderingError) {
        let encoding = metal_pixel_encoding(space: context.destination)
        let color = source.pixelFormat == destination.pixelFormat ? nil : ImagePresentation.ColorMapping(from: encoding, to: encoding)
        let overlaps = source !== destination && StorageIdentity.overlaps(source, destination)
        let intermediate = try overlaps ? effectTexture(like: source, label: "Effects.Transfer") : nil
        let staged = try intermediate.map { texture throws(RenderingError) in try ImagePresentation.copy(source, into: texture) } ?? []
        let copied = try source === destination ? [] : ImagePresentation.copy(intermediate ?? source, into: destination, color: color)
        try encode(staged + copied)
    }
}
