internal import Algorithms
public import Containers
internal import CoreGraphics
internal import Encoding
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EffectTextures: Editable, Sendable {
    public var source: (any MTLTexture)? = nil
    public var destination: any MTLTexture
    public var session: ComputeEffectSession
    @Init(.ignore) var limit: EffectLimit? = nil
}

extension EffectTextures {
    func content() throws(RenderingError) -> any MTLTexture { try RenderingError.require(source, or: .unmet(.requiredInput)) }

    func admit(on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.requireMatchingExtent([source].compactMap(\.self), destination)
        try RenderingError.require(destination.device === device && session.device === device, .sameDevice)
        try RenderingError.require(destination.allows(.shaderWrite) || destination.allows(.renderTarget), .textureUsage(.shaderWrite))
    }

    func working(_ transfer: shading_color_transfer, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, encoding: shading_color_pixel) {
        try working(in: shading_color_encoding(primaries: frame.context.destination.displayEncoding.primaries, transfer: transfer), of: frame, into: &graph)
    }

    func working(in wanted: shading_color_encoding, of frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, encoding: shading_color_pixel) {
        let source = try content()
        let (given, output) = (shading_color_pixel(space: frame.context.destination), shading_color_pixel(encoding: wanted, alpha: .premultiplied))
        let isAlike = given.stored(in: source.pixelFormat).encoding == wanted && source.pixelFormat.canFilter(on: source.device)
        let light = try isAlike ? source : graph.effectTexture(like: source, format: source.pixelFormat.working(on: source.device), label: "Effects.Working")
        try graph.transferEffect(source, into: light, from: isAlike ? output : given, to: output)
        return (light, output)
    }

    func lit(
        in encoding: shading_color_encoding, of frame: EffectFrame, label: String, into graph: inout PassGraph,
        _ draw: (_ light: (any MTLTexture)?, _ picture: any MTLTexture, inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) {
        let light = try source.map { _ throws(RenderingError) in try working(in: encoding, of: frame, into: &graph).picture }
        let picture = try graph.effectTexture(like: destination, format: .rgba16Float, label: label, usage: [.shaderRead, .shaderWrite, .renderTarget])
        try draw(light, picture, &graph)
        try present(picture, as: shading_color_pixel(encoding: encoding, alpha: .premultiplied), in: frame, into: &graph)
    }

    func filter(
        in frame: EffectFrame, into graph: inout PassGraph, _ passes: (_ input: any MTLTexture, _ output: any MTLTexture, inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) {
        let light = try working(in: frame.context.working(for: content()).displayEncoding, of: frame, into: &graph)
        let isDirect = shading_color_pixel(space: frame.context.destination).stored(in: destination.pixelFormat).encoding == light.encoding.encoding
        let format = [light.picture, destination].map(\.pixelFormat.working).contains(.rgba32Float) ? MTLPixelFormat.rgba32Float.working(on: destination.device) : .rgba16Float
        let writes = isDirect && destination.allows(.shaderWrite) && !StorageIdentity.overlaps(light.picture, destination)
        let output = try writes ? destination : graph.effectTexture(like: destination, format: format, label: "Effects.Filtered")
        try EffectLibrary.encode(passes(light.picture, output, &graph), into: &graph)
        try present(output, as: light.encoding, in: frame, into: &graph)
    }

    func present(_ picture: any MTLTexture, as encoding: shading_color_pixel, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try graph.transferEffect(picture, into: destination, from: encoding, to: shading_color_pixel(space: frame.context.destination))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROLES]

extension Dictionary where Key: RawRepresentable<UInt32>, Value == Pass.Plan.Resource? {
    static func expected(where reads: [Key: Bool]) -> Self { expected(reads.filter { _, isRead in isRead }.keys) }
    static func pictures(_ textures: [Key: (any MTLTexture)?]) -> Self { textures.mapValues { texture in texture.map { texture in .texture(texture) } } }
}

extension Dictionary where Key: RawRepresentable<UInt32>, Value == Pass.Plan.Resource {
    static func pictures(_ textures: [Key: (any MTLTexture)?]) -> Self { textures.compactMapValues { texture in texture.map { texture in .texture(texture) } } }
}

// --- [FORMATS]

extension FieldPicture {
    var covering: field_lane {
        switch source {
        case .texture(let texture): texture.pixelFormat.hasAlpha ? .w : .x
        case .image where holds == .data, .file where holds == .data: .x
        case .image(let image): [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) ? .luminance : .w
        case .file: .luminance
        case .content, .made: .w
        }
    }
}

extension MTLPixelFormat {
    var hasAlpha: Bool { layout.has_alpha }

    var working: Self {
        switch self {
        case .r32Float, .rg32Float, .rgba32Float: .rgba32Float
        default: .rgba16Float
        }
    }

    func working(on device: any MTLDevice) -> Self { device.supports32BitFloatFiltering ? working : .rgba16Float }
}

// --- [TRANSFERS]

extension PassGraph {
    mutating func effectPath(
        from source: any MTLTexture, into destination: (any MTLTexture)? = nil, passes: Int, format: MTLPixelFormat? = nil, label: String, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> [any MTLTexture] {
        let end = [destination].compactMap(\.self)
        let count = max(passes, end.count) - end.count
        let links = try (0..<min(count, 2)).map { _ throws(RenderingError) in try effectTexture(like: destination ?? source, format: format, label: label, usage: usage) }
        return [source] + links.cycled().prefix(count) + end
    }

    mutating func effectTexture(
        like texture: any MTLTexture, size: SIMD2<Int>? = nil, format: MTLPixelFormat? = nil, label: String, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture { try self.texture(.plane(format ?? texture.pixelFormat, over: size ?? texture.extent, usage: usage), label: label) }

    mutating func clearEffect(_ target: any MTLTexture) throws(RenderingError) {
        try target.allows(.shaderWrite)
            ? encode(Pass.fields([FieldTarget(.value(0), into: target)], over: FieldBox(SIMD2(1, 1))).passes) : renderPass(descriptor: .color(target, load: .clear), label: "Effects.Clear") { _ in }
    }

    mutating func transferEffect(_ source: any MTLTexture, into destination: any MTLTexture, context: EffectContext) throws(RenderingError) {
        let encoding = shading_color_pixel(space: context.destination)
        try transferEffect(source, into: destination, from: encoding, to: encoding)
    }

    mutating func transferEffect(
        _ source: any MTLTexture, into destination: any MTLTexture, from input: shading_color_pixel, to output: shading_color_pixel, highlights: HighlightMapping? = nil
    ) throws(RenderingError) {
        let (read, write) = (input.stored(in: source.pixelFormat), output.stored(in: destination.pixelFormat))
        let isUnchanged = read.encoding == write.encoding && read.alpha == write.alpha && highlights == nil
        let isHeld = isUnchanged && source === destination
        let picture = try !isHeld && StorageIdentity.overlaps(source, destination) ? cut(source, to: MTLRegionMake2D(0, 0, source.width, source.height)) : source
        let color = ImagePresentation.ColorMapping(from: input, to: output, highlights: highlights)
        let copies = isUnchanged && picture.canCopy(to: destination)
        try RenderingError.require(isHeld || copies || picture.allows(.shaderRead), .textureUsage(.shaderRead))
        try encode(
            isHeld
                ? []
                : copies
                    ? [.copy(from: picture, to: destination)]
                    : destination.allows(.shaderWrite)
                        ? ImagePresentation.copy(picture, into: destination, color: color) : ImagePresentation(blend: .disabled).passes(picture, into: destination, color: color))
    }

    public mutating func pyramid(
        of picture: any MTLTexture, levels: Int = .max, reduction: imaging_pyramid_reduction = .mean, pixelFormat: MTLPixelFormat = .rgba16Float,
        converting color: (from: shading_color_pixel, to: shading_color_pixel)? = nil
    ) throws(RenderingError) -> any MTLTexture {
        let pyramid = try MipPyramid(width: picture.width, height: picture.height, pixelFormat: pixelFormat, levels: levels, in: &self)
        switch color {
        case let color?:
            try transferEffect(picture, into: pyramid.levels[0], from: color.from, to: color.to)
            try EffectLibrary.encode(pyramid.reductions(by: reduction), into: &self)
        case nil: try EffectLibrary.encode(MipPyramid.passes(of: picture, into: pyramid.levels, reduction: reduction), into: &self)
        }
        return pyramid.texture
    }

    mutating func leveled(_ picture: (any MTLTexture)?) throws(RenderingError) -> (any MTLTexture)? {
        switch picture {
        case let flat? where flat.textureType == .type2D && flat.mipmapLevelCount < MipPyramid.levelCount(width: flat.width, height: flat.height): try pyramid(of: flat)
        default: picture
        }
    }
}
