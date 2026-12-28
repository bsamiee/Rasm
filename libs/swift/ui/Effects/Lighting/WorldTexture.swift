internal import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WorldTexture: Equatable, Sendable {
    public enum Map: Sendable {
        case color
        case tangentNormal
        case signedTangentNormal
    }

    public var tileSize: Float
    public var rotation: Angle = .zero
    public var sharpness: Float = 4
    public var variation: Float = 1
    public var origin: SIMD3<Float> = .zero
    public var seed: UInt32 = 0
    public var rotationVariation: Float? = nil
    public var blendExponent: Float = 2
    public var normalStrength: Float = 1

    public func encode(
        image: any MTLTexture, as map: Map, positions: any MTLTexture, normals: any MTLTexture, objectIDs: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph,
        charts: (any MTLTexture)? = nil, colorAlpha: metal_pixel_alpha = .straight
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try output.requireExtent(of: [positions, normals, objectIDs, charts].compactMap(\.self))
        try objectIDs.requireFormat(in: [.r8Uint, .r16Uint, .r32Uint])
        try charts?.requireFormat(in: [.r32Uint])
        let usesFloat32 = [.r32Float, .rg32Float, .rgba32Float].contains(image.pixelFormat)
        try RenderingError.require(device.supports32BitFloatFiltering || !usesFloat32, .pixelFormat(image.pixelFormat))
        try RenderingError.require(map == .color || output.pixelFormat.storesSignedNormal, .pixelFormat(output.pixelFormat))
        let (code, tile): (shader_tile_map, any MTLTexture) =
            switch (map, colorAlpha) {
            case (.color, .straight): (.color, try Self.colorPyramid(image, format: usesFloat32 ? .rgba32Float : .rgba16Float, into: &graph))
            case (.color, .opaque): (.opaque, image)
            case (.color, _): (.color, image)
            case (.tangentNormal, _) where !image.pixelFormat.appliesSRGBTransfer: (.encoded_normal, image)
            case (.signedTangentNormal, _) where image.pixelFormat.storesSignedNormal: (.signed_normal, image)
            case (.tangentNormal, _), (.signedTangentNormal, _): throw RenderingError.unmet(.pixelFormat(image.pixelFormat))
            }
        let record = shader_world_texture(
            origin: SIMD4(origin, 0), tile: tileSize.isFinite && tileSize > 0 ? tileSize : 0.000001, sharpness: min(max(sharpness, 1), 32), rotation: Float(rotation.radians),
            variation: min(max(variation, 0), 1), seed: seed, rotation_variation: min(max(rotationVariation ?? variation, 0), 1), blend_exponent: min(max(blendExponent, 0.25), 16),
            normal_strength: max(normalStrength, 0))
        try EffectLibrary.encode(
            [EffectLibrary.pass("world_texture", textures: [output, positions, normals, objectIDs, tile, charts], buffers: [.value(record)], constants: [0: .uint32(code.rawValue)])], into: &graph)
    }

    private static func colorPyramid(_ source: any MTLTexture, format: MTLPixelFormat, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let pyramid = try MipPyramid(width: source.width, height: source.height, pixelFormat: format, in: &graph)
        try EffectLibrary.encode(pyramid.passes { base in EffectLibrary.pass("world_texture_associate", textures: [base, source]) }, into: &graph)
        return pyramid.texture
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLPixelFormat { fileprivate var storesSignedNormal: Bool { [.rgba8Snorm, .rgba16Snorm, .rgba16Float, .rgba32Float].contains(self) } }
