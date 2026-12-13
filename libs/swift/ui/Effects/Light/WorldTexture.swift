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
    public var rotation: Angle
    public var sharpness: Float
    public var variation: Float

    public init(tileSize: Float, rotation: Angle = .zero, sharpness: Float = 4, variation: Float = 1) {
        self.tileSize = tileSize
        self.rotation = rotation
        self.sharpness = sharpness
        self.variation = variation
    }

    public func encode(
        image: any MTLTexture, as map: Map, positions: any MTLTexture, normals: any MTLTexture, objectIDs: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let name =
            switch map {
            case .color: "finish_world_texture_color"
            case .tangentNormal: "finish_world_texture_normal"
            }
        let parameters = VisualShaderParameters([SIMD4(max(tileSize, 0.000001), min(max(sharpness, 1), 32), Float(rotation.radians), min(max(variation, 0), 1))])
        let surfaces = [positions, normals, objectIDs]
        try RenderingError.require(surfaces.allSatisfy { ($0.width, $0.height) == (output.width, output.height) }, .matchingExtent)
        try RenderingError.require([.r8Uint, .r16Uint, .r32Uint].contains(objectIDs.pixelFormat), .pixelFormat(objectIDs.pixelFormat))
        try parameters.encode(name, output: output, into: &graph, inputs: surfaces + [image])
    }
}
