internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct WorldTexture: Equatable, Sendable {
    public enum Map: Sendable {
        case color
        case tangentNormal
        case signedTangentNormal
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
        charts: (any MTLTexture)? = nil, colorAlpha: PixelAlpha = .straight
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        let geometry = [positions, normals, objectIDs, charts].compactMap(\.self)
        try output.validateWrite(inputs: geometry + [image], device: device, matchingSize: false)
        try RenderingError.require(geometry.allSatisfy { ($0.width, $0.height) == (output.width, output.height) }, .matchingExtent)
        try RenderingError.require([.r8Uint, .r16Uint, .r32Uint].contains(objectIDs.pixelFormat), .pixelFormat(objectIDs.pixelFormat))
        try charts?.validateField(inputs: [], device: device, formats: [.r32Uint])
        let usesFloat32 = [.r32Float, .rg32Float, .rgba32Float].contains(image.pixelFormat)
        try RenderingError.require(device.supports32BitFloatFiltering || !usesFloat32, .pixelFormat(image.pixelFormat))
        try RenderingError.require(map == .color || output.pixelFormat.storesSignedNormal, .pixelFormat(output.pixelFormat))
        let (kernel, tile): (String, any MTLTexture) =
            switch (map, colorAlpha) {
            case (.color, .straight): ("world_texture_color", try Self.colorPyramid(image, format: usesFloat32 ? .rgba32Float : .rgba16Float, into: &graph))
            case (.color, .opaque): ("world_texture_opaque", image)
            case (.color, _): ("world_texture_color", image)
            case (.tangentNormal, _) where !image.pixelFormat.appliesSRGBTransfer: ("world_texture_normal", image)
            case (.signedTangentNormal, _) where image.pixelFormat.storesSignedNormal: ("world_texture_signed_normal", image)
            case (.tangentNormal, _), (.signedTangentNormal, _): throw RenderingError(.unmet(.pixelFormat(image.pixelFormat)))
            }
        let record = WorldTextureRecord(
            origin: SIMD4(origin, 0), tile: tileSize.isFinite && tileSize > 0 ? tileSize : 0.000001, sharpness: min(max(sharpness, 1), 32), rotation: Float(rotation.radians),
            variation: min(max(variation, 0), 1), seed: seed, rotationVariation: min(max(rotationVariation ?? variation, 0), 1), blendExponent: min(max(blendExponent, 0.25), 16),
            normalStrength: max(normalStrength, 0))
        try EffectLibrary.encode([EffectLibrary.pass(kernel, textures: [output, positions, normals, objectIDs, tile, charts], buffers: [.value(record)])], into: &graph)
    }

    private static func colorPyramid(_ source: any MTLTexture, format: MTLPixelFormat, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: source.width, height: source.height, mipmapped: true)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let pyramid = try source.device.texture(descriptor)
        try EffectLibrary.encode([EffectLibrary.pass("world_texture_associate", textures: [pyramid, source])], into: &graph)
        switch pyramid.mipmapLevelCount {
        case 1: ()
        default:
            try graph.computePass(label: "World texture mipmaps", usages: [.init(resource: pyramid, access: .readWrite(stages: .blit))]) { scope in scope.encoder.generateMipmaps(texture: pyramid) }
        }
        return pyramid
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLPixelFormat { fileprivate var storesSignedNormal: Bool { [.rgba8Snorm, .rgba16Snorm, .rgba16Float, .rgba32Float].contains(self) } }
