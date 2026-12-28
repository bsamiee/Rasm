internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    func requireExtent(of textures: [any MTLTexture]) throws(RenderingError) {
        try RenderingError.require(textures.allSatisfy { texture in texture.width == width && texture.height == height }, .matchingExtent)
    }

    func requireFormat(in formats: [MTLPixelFormat]) throws(RenderingError) { try RenderingError.require(formats.contains(pixelFormat), .pixelFormat(pixelFormat)) }
}

extension PassGraph {
    mutating func effectTexture(
        like texture: any MTLTexture, extent: SIMD2<Int>? = nil, format: MTLPixelFormat? = nil, label: String, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        let extent = extent ?? SIMD2(texture.width, texture.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format ?? texture.pixelFormat, width: extent.x, height: extent.y, mipmapped: false)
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
