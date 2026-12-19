internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct WorldTexture: Equatable, Sendable {
    public enum Map: Sendable {
        case color
        case tangentNormal
    }

    public var tileSize: Float
    public var origin: SIMD3<Float>
    public var seed: UInt32
    public var rotation: Angle
    public var sharpness: Float
    public var variation: Float
    public var rotationVariation: Float?
    public var blendExponent: Float
    public var normalStrength: Float

    public init(
        tileSize: Float, rotation: Angle = .zero, sharpness: Float = 4, variation: Float = 1, origin: SIMD3<Float> = .zero, seed: UInt32 = 0, rotationVariation: Float? = nil, blendExponent: Float = 2,
        normalStrength: Float = 1
    ) {
        self.tileSize = tileSize
        self.origin = origin
        self.seed = seed
        self.rotation = rotation
        self.sharpness = sharpness
        self.variation = variation
        self.rotationVariation = rotationVariation
        self.blendExponent = blendExponent
        self.normalStrength = normalStrength
    }

    public func encode(
        image: any MTLTexture, as map: Map, positions: any MTLTexture, normals: any MTLTexture, objectIDs: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph,
        charts: (any MTLTexture)? = nil
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        let textures = [positions, normals, objectIDs, image, charts]
        try output.validateWrite(inputs: textures.compactMap(\.self), device: device, matchingSize: false)
        try RenderingError.require([positions, normals, objectIDs, charts].compactMap(\.self).allSatisfy { ($0.width, $0.height) == (output.width, output.height) }, .matchingExtent)
        try RenderingError.require([.r8Uint, .r16Uint, .r32Uint].contains(objectIDs.pixelFormat), .pixelFormat(objectIDs.pixelFormat))
        try charts?.validateField(inputs: [], device: device, formats: [.r32Uint])
        try RenderingError.require(device.supports32BitFloatFiltering || ![.r32Float, .rg32Float, .rgba32Float].contains(image.pixelFormat), .pixelFormat(image.pixelFormat))
        let kernel =
            switch map {
            case .color: "world_texture_color"
            case .tangentNormal where image.pixelFormat.appliesSRGBTransfer: throw RenderingError(.unmet(.pixelFormat(image.pixelFormat)))
            case .tangentNormal where ![.rgba8Snorm, .rgba16Snorm, .rgba16Float, .rgba32Float].contains(output.pixelFormat): throw RenderingError(.unmet(.pixelFormat(output.pixelFormat)))
            case .tangentNormal: "world_texture_normal"
            }
        let record = WorldTextureRecord(
            origin: SIMD4(origin, 0), tile: tileSize.isFinite && tileSize > 0 ? tileSize : 0.000001, sharpness: min(max(sharpness, 1), 32), rotation: Float(rotation.radians),
            variation: min(max(variation, 0), 1), seed: seed, rotation_variation: min(max(rotationVariation ?? variation, 0), 1), blend_exponent: min(max(blendExponent, 0.25), 16),
            normal_strength: max(normalStrength, 0))
        try EffectLibrary.encode([EffectLibrary.pass(kernel, textures: [output] + textures, buffers: [.value(record)])], into: &graph)
    }
}
