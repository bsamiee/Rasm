internal import Color
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

extension FinishingEffect {
    @MemberwiseInit(.public) public struct StructureTensor: Equatable, Sendable {
        public var coherence: Float = 0.5
        public var baseSigma: Float = 0.65
        public var coherenceScale: Float = 1.85

        fileprivate var share: Float { coherence.isFinite ? simd_clamp(coherence, 0, 1) : 0.5 }

        fileprivate func measured(
            from source: any MTLTexture, guides: [imaging_structure_role: any MTLTexture] = [:], in graph: inout PassGraph
        ) throws(RenderingError) -> (tensor: any MTLTexture, pass: Pass) {
            let tensor = try graph.effectTexture(like: source, format: .rgba16Float, label: "Finishing.StructureTensor")
            let structure = imaging_structure(deviation: max(0, baseSigma) + max(0, coherenceScale) * share)
            return (tensor, .plan(structure.plan(of: guides.merging([.picture: source]) { guide, _ in guide }, into: tensor)))
        }
    }

    @MemberwiseInit(.public) public struct Contours: ComputeEffect, Equatable {
        public var sharpness: Float
        public var threshold: Float
        public var lineWidth: Float
        public var ink: Color
        public var paper: Color
        public var structure: StructureTensor = StructureTensor()
        public var sharpnessScale: Float = 0.035
        public var fill: Float = 0

        public var authoredColors: Set<Color> { [ink, paper] }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source])
            try RenderingError.require([sharpness, threshold, lineWidth, sharpnessScale].allSatisfy(\.isFinite) && sharpness > 0 && threshold >= 0 && lineWidth > 0 && sharpnessScale > 0, .parameters)
            let record = Pass.Argument.value(
                Coherent_lines(
                    ink: FinishingEffect.light(ink, in: frame.context, for: source.pixelFormat), paper: FinishingEffect.light(paper, in: frame.context, for: source.pixelFormat),
                    light: .init(Gamut.sRGB.luminanceWeights), width: simd_clamp(lineWidth, 0.25, Float(max(source.width, source.height))), threshold: threshold, softness: sharpnessScale / sharpness,
                    coherence: structure.share, fill: max(0, fill)))
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let response = try graph.effectTexture(like: input, format: .rgba16Float, label: "Finishing.ContourResponse")
                let (tensor, measuring) = try structure.measured(from: input, in: &graph)
                return [
                    measuring, Pass("imaging_line_response", bindings: Pass.bindings([response, input, tensor], buffers: [record]), library: .imaging),
                    Pass("imaging_coherent_lines", bindings: Pass.bindings([output, input, response], buffers: [record]), library: .imaging)
                ]
            }
        }
    }

    @MemberwiseInit(.public) public struct Hatching: ComputeEffect {
        public var layers: [Hatch_layer]
        public var fallbackAngle: Angle
        public var ink: Color
        public var paper: Color
        public var structure: StructureTensor = StructureTensor()
        public var guides: [imaging_structure_role: any MTLTexture] = [:]
        public var seed: UInt32 = 0
        public var orientationStrength: Float = 1
        public var toning: Float = 0

        public var authoredColors: Set<Color> { [ink, paper] }

        private func rows(_ layer: Hatch_layer, following: Float) -> imaging_stripe_field? {
            let rows = Stripes(
                spacing: layer.spacing, pitch: layer.pitch, stagger: layer.stagger, angle: layer.angle, hand: fallbackAngle.turned, following: following, crowding: layer.crowding, middle: 0.5,
                reach: 4, tone: SIMD4(-Gamut.sRGB.luminanceWeights, 0), ground: 1, slack: 0, interval: 0, level: 0)
            return following > 0 || layer.crowding != .zero ? imaging_stripe_field(rows: rows, motion: motion_field()) : nil
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source])
            let limit = Int(hatch_most_layers)
            let following = orientationStrength.isFinite ? simd_clamp(orientationStrength, 0, 1) : 1
            try RenderingError.require(layers.count <= limit, .capacity(layers.count, limit: limit))
            try RenderingError.require(layers.allSatisfy { $0.spacing.isFinite && $0.spacing >= 1 && $0.pitch.isFinite && $0.pitch > 0 && $0.angle.isFinite }, .parameters)
            let record = ImagingLayout.Hatching(
                ink: FinishingEffect.light(ink, in: frame.context, for: source.pixelFormat), paper: FinishingEffect.light(paper, in: frame.context, for: source.pixelFormat),
                luminance: .init(Gamut.sRGB.luminanceWeights), hand: fallbackAngle.turned, following: following, toning: toning.isFinite ? simd_clamp(toning, 0, 1) : 0, bend: 0,
                relief: hatch_relief_none, layers: UInt32(layers.count), seed: seed)
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let form = try following > 0 && !layers.isEmpty ? structure.measured(from: input, guides: guides, in: &graph) : nil
                let solved = try layers.map { layer throws(RenderingError) in
                    try rows(layer, following: following).map { field throws(RenderingError) in
                        try field.solved(over: SIMD2(input.width, input.height), following: form?.tensor, tone: layer.crowding == .zero ? nil : input, outlines: guides[.outlines]) {
                            grid throws(RenderingError) in try graph.effectTexture(like: input, extent: grid, format: .rgba32Float, label: "Finishing.HatchRows")
                        }
                    }
                }
                func slots(_ textures: [(any MTLTexture)?]) -> [(any MTLTexture)?] { textures + repeatElement(nil, count: limit - textures.count) }
                let bindings = Pass.bindings(
                    [output, input, nil] + slots(solved.map { $0?.stripes }) + slots(solved.map { $0?.waves }) + [guides[.outlines]] + slots([]),
                    buffers: [.value(record), .array(layers.isEmpty ? [Hatch_layer()] : layers)])
                return [form?.pass].compactMap(\.self) + solved.compactMap { $0?.pass } + [Pass("imaging_hatching", bindings: bindings, library: .imaging)]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FinishingEffect {
    internal static func light(_ color: Color, in context: EffectContext, for format: MTLPixelFormat) -> SIMD4<Float> {
        let light = EffectContext.convertLinearDisplayP3(context.resolveRGBA(color), to: context.destination.stored(in: format).linear)
        return light * SIMD4(light.w, light.w, light.w, 1)
    }
}
