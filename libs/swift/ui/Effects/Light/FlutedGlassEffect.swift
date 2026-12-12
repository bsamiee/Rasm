public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct FlutedGlassEffect: InlineSurfaceEffect, ComputeEffect {
    public enum Profile: UInt8, Equatable, Sendable { case rounded, reeded, block }

    public var profile: Profile
    public var pitch: CGFloat
    public var angle: Angle
    public var depth: CGFloat
    public var blur: CGFloat
    public var highlight: Float
    public var refractiveIndex: Float
    public var preservesText: Float
    public var strength: Float

    public init(
        profile: Profile = .rounded, pitch: CGFloat, angle: Angle = .zero, depth: CGFloat, blur: CGFloat = 1.5, highlight: Float = 0.48, refractiveIndex: Float = 1.52, preservesText: Float = 0.7,
        strength: Float = 1
    ) {
        self.profile = profile
        self.pitch = pitch
        self.angle = angle
        self.depth = depth
        self.blur = blur
        self.highlight = highlight
        self.refractiveIndex = refractiveIndex
        self.preservesText = preservesText
        self.strength = strength
    }

    public var degradesOnReduceTransparency: Bool { true }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let reach = max(depth, 0) + max(blur, 0) + context.pixelLength
        return .layer(parameters.shader("fluted_glass_finish"), maxSampleOffset: CGSize(width: reach, height: reach))
    }

    public func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        try VisualShaderParameters.require(
            (source.width, source.height) == (destination.width, destination.height), "FlutedGlassEffect", "Refraction requires equally sized source and destination textures")
        try parameters.encode("finish_fluted_glass", output: destination, inputs: [source], into: &graph)
    }

    private var parameters: VisualShaderParameters {
        VisualShaderParameters([
            SIMD4(Float(profile.rawValue), Float(max(pitch, 0.25)), Float(max(depth, 0)), Float(max(blur, 0))),
            SIMD4(Float(angle.radians), min(max(highlight, 0), 1), max(refractiveIndex, 1.001), min(max(preservesText, 0), 1)), SIMD4(min(max(strength, 0), 1), 0, 0, 0)
        ])
    }
}
