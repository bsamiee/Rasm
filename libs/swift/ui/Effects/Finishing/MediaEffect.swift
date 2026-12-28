internal import Color
public import CoreGraphics
internal import CoreText
internal import EffectsLayout
internal import Imaging
public import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency internal import MetalKit
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum MediaFunction: String, EffectFunction {
    case dither

    var usage: Shader.UsageType { .colorEffect }
}

public enum MediaEffect: Sendable {
    @MemberwiseInit(.public) public struct Halftone: ComputeEffect {
        public var screens: ImagePrint.Screens
        public var corner: SIMD2<Float>? = nil

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let gamut = frame.context.destination.stored(in: source.pixelFormat).gamut
            let steps: [ImageColorStep] = [.init(Affine_parameters(from: gamut, to: .sRGB)), .halftone(screens, corner: corner), .init(Affine_parameters(from: .sRGB, to: gamut))]
            let program = try ImageColorProgram(prepared: steps, using: Renderer.shared(for: textures.session.device))
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in try program.passes(from: input, into: output)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == MediaEffect.Dither { public static var dither: Self { Self() } }
