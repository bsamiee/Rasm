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
        let output = shading_color_pixel(encoding: wanted, alpha: .premultiplied)
        return (try graph.sampled(content(), from: .init(space: frame.context.destination), to: output), output)
    }

    func lit(
        in encoding: shading_color_encoding, of frame: EffectFrame, label: String, into graph: inout PassGraph,
        _ draw: (_ light: (any MTLTexture)?, _ picture: any MTLTexture, inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) {
        let output = shading_color_pixel(encoding: encoding, alpha: .premultiplied)
        let light = try source.map { source throws(RenderingError) in try graph.sampled(source, from: .init(space: frame.context.destination), to: output) }
        let format = destination.pixelFormat.working(on: destination.device, including: light?.pixelFormat)
        let picture = try graph.effectTexture(like: destination, format: format, label: label, usage: [.shaderRead, .shaderWrite, .renderTarget])
        try draw(light, picture, &graph)
        try present(picture, as: output, in: frame, into: &graph)
    }

    func filter(
        in frame: EffectFrame, into graph: inout PassGraph, _ passes: (_ input: any MTLTexture, _ output: any MTLTexture, inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) {
        let light = try working(.linear, in: frame, into: &graph)
        let linear = frame.context.destination.stored(in: destination.pixelFormat).displayEncoding.transfer == .linear
        let writes = linear && destination.allows(.shaderWrite) && !StorageIdentity.overlaps(light.picture, destination)
        let format = destination.pixelFormat.working(on: destination.device, including: light.picture.pixelFormat)
        let output = try writes ? destination : graph.effectTexture(like: destination, format: format, label: "Effects.Filtered")
        try EffectLibrary.encode(passes(light.picture, output, &graph), into: &graph)
        try present(output, as: light.encoding, in: frame, into: &graph)
    }

    func present(_ picture: any MTLTexture, as encoding: shading_color_pixel, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try graph.transferEffect(picture, into: destination, from: encoding, to: shading_color_pixel(space: frame.context.destination))
    }
}

// --- [ROLES] ---------------------------------------------------------------------------

extension Dictionary where Key: RawRepresentable<UInt32>, Value == Pass.Plan.Resource? {
    static func expected(where reads: [Key: Bool]) -> Self { expected(reads.filter { _, isRead in isRead }.keys) }
    static func pictures(_ textures: [Key: (any MTLTexture)?]) -> Self { textures.mapValues { texture in texture.map { texture in .texture(texture) } } }
}

extension Dictionary where Key: RawRepresentable<UInt32>, Value == Pass.Plan.Resource {
    static func pictures(_ textures: [Key: (any MTLTexture)?]) -> Self { textures.compactMapValues { texture in texture.map { texture in .texture(texture) } } }
}

// --- [FORMATS] -------------------------------------------------------------------------

extension FieldPicture {
    var covering: field_lane {
        switch source {
        case .texture(let texture): texture.pixelFormat.layout.has_alpha ? .w : .x
        case .image where holds == .data, .file where holds == .data: .x
        case .image(let image): [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) ? .luminance : .w
        case .file: .luminance
        case .content, .made: .w
        }
    }
}

extension MTLPixelFormat {
    func working(on device: any MTLDevice, including input: Self? = nil) -> Self {
        let wide = layout.component == .float || input?.layout.component == .float
        return wide && device.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
    }
}

// --- [TRANSFERS] -----------------------------------------------------------------------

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

    mutating func sampled(_ picture: any MTLTexture, from given: shading_color_pixel, to wanted: shading_color_pixel) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(picture.pixelFormat.layout.sampled == .float, .pixelFormat(.rgba16Float))
        let stored = given.stored(in: picture.pixelFormat)
        let direct = stored.encoding == wanted.encoding && stored.alpha == wanted.alpha && picture.pixelFormat.canFilter(on: picture.device)
        func converted() throws(RenderingError) -> any MTLTexture {
            try RenderingError.require(picture.textureType == .type2D, .textureType(.type2D))
            let light = try effectTexture(like: picture, format: picture.pixelFormat.working(on: picture.device), label: "Effects.Working")
            try transferEffect(picture, into: light, from: given, to: wanted)
            return light
        }
        return try direct ? picture : converted()
    }

    mutating func transferEffect(
        _ source: any MTLTexture, into destination: any MTLTexture, from input: shading_color_pixel, to output: shading_color_pixel, highlights: HighlightMapping? = nil
    ) throws(RenderingError) {
        let (read, write) = (input.stored(in: source.pixelFormat), output.stored(in: destination.pixelFormat))
        let isUnchanged = read.encoding == write.encoding && read.alpha == write.alpha && highlights == nil
        let held = isUnchanged && source === destination
        let picture = try !held && StorageIdentity.overlaps(source, destination) ? cut(source, to: MTLRegionMake2D(0, 0, source.width, source.height)) : source
        func converted() throws(RenderingError) -> [Pass] {
            try RenderingError.require(picture.allows(.shaderRead), .textureUsage(.shaderRead))
            let color = ImagePresentation.ColorMapping(from: input, to: output, highlights: highlights)
            return try destination.allows(.shaderWrite)
                ? ImagePresentation.copy(picture, into: destination, color: color) : ImagePresentation(blend: .disabled).passes(picture, into: destination, color: color)
        }
        try encode(held ? [] : isUnchanged && picture.canCopy(to: destination) ? [.copy(from: picture, to: destination)] : converted())
    }

    public mutating func pyramid(
        of picture: any MTLTexture, levels: Int = .max, reduction: imaging_pyramid_reduction = .mean, pixelFormat: MTLPixelFormat = .rgba16Float,
        converting color: (from: shading_color_pixel, to: shading_color_pixel)? = nil
    ) throws(RenderingError) -> any MTLTexture {
        let pyramid = try MipPyramid(width: picture.width, height: picture.height, pixelFormat: pixelFormat, levels: levels, in: &self)
        let passes =
            switch color {
            case let color?: try ImagePresentation.copy(picture, into: pyramid.levels[0], color: .init(from: color.from, to: color.to)) + pyramid.reductions(by: reduction)
            case nil: try MipPyramid.passes(of: picture, into: pyramid.levels, reduction: reduction)
            }
        try EffectLibrary.encode(passes, into: &self)
        return pyramid.texture
    }

    mutating func leveled(_ picture: (any MTLTexture)?, encodedAs color: shading_color_pixel? = nil) throws(RenderingError) -> (any MTLTexture)? {
        try picture.map { flat throws(RenderingError) in
            let levels = MipPyramid.levelCount(width: flat.width, height: flat.height)
            let conversion: (from: shading_color_pixel, to: shading_color_pixel)? = color.flatMap { pixel in
                pixel.stored(in: flat.pixelFormat).encoding.transfer == .linear ? nil : (pixel, shading_color_pixel(encoding: pixel.encoding.linear, alpha: pixel.alpha))
            }
            let needsLevels = flat.textureType == .type2D && levels > 1 && (conversion != nil || flat.mipmapLevelCount < levels || !flat.pixelFormat.canFilter(on: flat.device))
            return try needsLevels ? pyramid(of: flat, pixelFormat: flat.pixelFormat.working(on: flat.device), converting: conversion) : flat
        }
    }
}
