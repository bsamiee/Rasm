internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct WorldTexture: Equatable, Sendable {
    public enum Map: Sendable {
        case color
        case tangentNormal

        fileprivate var kernel: String {
            switch self {
            case .color: "world_texture_color"
            case .tangentNormal: "world_texture_normal"
            }
        }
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
        image: any MTLTexture, as map: Map, positions: any MTLTexture, normals: any MTLTexture, objectIDs: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let surfaces = [positions, normals, objectIDs]
        try RenderingError.require(surfaces.allSatisfy { ($0.width, $0.height) == (output.width, output.height) }, .matchingExtent)
        try RenderingError.require([.r8Uint, .r16Uint, .r32Uint].contains(objectIDs.pixelFormat), .pixelFormat(objectIDs.pixelFormat))
        try output.validateField(inputs: surfaces + [image], device: graph.commandQueue.device, matchingSize: false)
        let record = WorldTextureRecord(
            origin: SIMD4(origin, 0), tile: max(tileSize, 0.000001), sharpness: min(max(sharpness, 1), 32), rotation: Float(rotation.radians), variation: min(max(variation, 0), 1), seed: seed,
            rotation_variation: min(max(rotationVariation ?? variation, 0), 1), blend_exponent: min(max(blendExponent, 0.25), 16), normal_strength: max(normalStrength, 0))
        try EffectLibrary.encode([EffectLibrary.pass(map.kernel, textures: [output] + surfaces + [image], buffers: [.value(record)])], into: &graph)
    }
}
