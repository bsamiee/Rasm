@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    func requireExtent(of textures: [any MTLTexture]) throws(RenderingError) {
        try RenderingError.require(textures.allSatisfy { texture in texture.width == width && texture.height == height }, .matchingExtent)
    }

    func requireFormat(in formats: [MTLPixelFormat]) throws(RenderingError) { try RenderingError.require(formats.contains(pixelFormat), .pixelFormat(pixelFormat)) }
}
