internal import Color
internal import CoreGraphics
internal import Foundation
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct StructureTensor: Equatable, Sendable {
    public var coherence: Float = 0.5
    public var baseSigma: Float = 0.65
    public var coherenceScale: Float = 1.85

    fileprivate var share: Float { coherence.share(or: 0.5) }

    fileprivate func measured(
        from source: any MTLTexture, guides: [imaging_structure_role: any MTLTexture] = [:], scale: Float, in graph: inout PassGraph
    ) throws(RenderingError) -> (tensor: any MTLTexture, pass: Pass) {
        let tensor = try graph.effectTexture(like: source, format: .rgba16Float, label: "Lines.StructureTensor")
        let structure = imaging_structure(deviation: scale * (max(0, baseSigma) + max(0, coherenceScale) * share))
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
        let (scale, working) = (frame.context.pixelScale, frame.context.working(for: source))
        try RenderingError.require([sharpness, threshold, lineWidth, sharpnessScale].allSatisfy(\.isFinite) && sharpness > 0 && threshold >= 0 && lineWidth > 0 && sharpnessScale > 0, .parameters)
        let record = Pass.Argument.value(
            Coherent_lines(
                ink: frame.context.light(ink, in: working), paper: frame.context.light(paper, in: working), light: .init(working.gamut.luminanceWeights),
                width: simd_clamp(scale * lineWidth, 0.25, Float(max(source.width, source.height))), threshold: threshold, softness: sharpnessScale / sharpness, coherence: structure.share,
                fill: max(0, fill)))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, graph throws(RenderingError) in
            let response = try graph.effectTexture(like: input, format: .rgba16Float, label: "Lines.Response")
            let (tensor, measuring) = try structure.measured(from: input, scale: scale, in: &graph)
            return [
                measuring, Pass("imaging_line_response", bindings: Pass.bindings([response, input, tensor], buffers: [record]), library: .imaging),
                Pass("imaging_coherent_lines", bindings: Pass.bindings([output, input, response], buffers: [record]), library: .imaging)
            ]
        }
    }
}

@MemberwiseInit(.public) public struct HatchedLines: RenderedEffect {
    public enum Relief: Equatable, Sendable {
        case height
        case encodedNormal

        fileprivate var kind: Hatch_relief { self == .height ? hatch_relief_height : hatch_relief_normal }
    }

    public var layers: [Hatch_layer]
    public var ink: Color
    public var paper: Color
    public var fallbackAngle: Angle = .zero
    public var orientationStrength: Float = 1
    public var structure: StructureTensor = StructureTensor()
    public var guides: [imaging_structure_role: any MTLTexture] = [:]
    public var relief: Relief = .height
    public var map: Image? = nil
    public var bend: Float = 0
    public var toning: Float = 0
    public var seed: UInt32 = 0

    public var authoredColors: Set<Color> { [ink, paper] }

    private var following: Float { layers.isEmpty ? 0 : orientationStrength.share(or: 1) }
    private var isStraight: Bool { following == 0 && layers.allSatisfy { layer in layer.crowding == .zero } }
    private var isDrawable: Bool {
        layers.count <= Int(hatch_most_layers) && layers.allSatisfy { layer in layer.spacing.isFinite && layer.spacing > 0 && layer.pitch.isFinite && layer.pitch > 0 && layer.angle.isFinite }
    }

    private func record(scale: Float = 1, ink: SIMD4<Float> = .zero, paper: SIMD4<Float> = .zero, weights: SIMD3<Float> = .zero) -> ImagingLayout.Hatching {
        ImagingLayout.Hatching(
            ink: ink, paper: paper, luminance: .init(weights), hand: fallbackAngle.turned, following: following, toning: toning.share(or: 0), bend: bend.isFinite ? scale * bend : 0,
            relief: relief.kind, layers: UInt32(layers.count), seed: seed)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        isDrawable
            ? EffectDraw(
                PictureFunction.hatching, record(), payload: Data(elements: layers), colors: [ink, paper].map(frame.context.resolveRGBA), images: [map],
                inlineFailure: isStraight ? nil : .textureInputs) : .unchanged
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try RenderingError.require(isDrawable, .parameters)
        return try isStraight
            ? draw(in: frame).encode(source: source, destination: textures.destination, in: frame, into: &graph, image: textures.image) : solve(source, in: frame, writing: textures, into: &graph)
    }

    private func solve(_ source: any MTLTexture, in frame: EffectFrame, writing textures: EffectTextures, into graph: inout PassGraph) throws(RenderingError) {
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, graph throws(RenderingError) in try solved(from: input, bentBy: textures.picture, into: output, in: frame.context, for: source, &graph)
        }
    }

    private func solved(
        from input: any MTLTexture, bentBy relief: (any MTLTexture)?, into output: any MTLTexture, in context: EffectContext, for source: any MTLTexture, _ graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let (scale, working) = (context.pixelScale, context.working(for: source))
        let layers = layers.map { layer in
            var scaled = layer
            scaled.spacing = max(1, scale * layer.spacing)
            return scaled
        }
        let form = try following > 0 ? structure.measured(from: input, guides: guides, scale: scale, in: &graph) : nil
        let rows = try layers.map { layer throws(RenderingError) in
            try rows(layer, weighing: working.gamut.luminanceWeights).map { field throws(RenderingError) in
                try field.solved(over: SIMD2(input.width, input.height), following: form?.tensor, tone: layer.crowding == .zero ? nil : input, outlines: guides[.outlines]) {
                    grid throws(RenderingError) in try graph.effectTexture(like: input, extent: grid, format: .rgba32Float, label: "Lines.Rows")
                }
            }
        }
        func slots(_ textures: [(any MTLTexture)?]) -> [(any MTLTexture)?] { textures + repeatElement(nil, count: Int(hatch_most_layers) - textures.count) }
        let record = record(scale: scale, ink: context.light(ink, in: working), paper: context.light(paper, in: working), weights: working.gamut.luminanceWeights)
        let bindings = Pass.bindings(
            [output, input, relief] + slots(rows.map { row in row?.stripes }) + slots(rows.map { row in row?.waves }) + [guides[.outlines]] + slots([]), buffers: [.value(record), .array(layers)])
        return [form?.pass].compactMap(\.self) + rows.compactMap { row in row?.pass } + [Pass("imaging_hatching", bindings: bindings, library: .imaging)]
    }

    private func rows(_ layer: Hatch_layer, weighing weights: SIMD3<Float>) -> imaging_stripe_field? {
        let rows = Stripes(
            spacing: layer.spacing, pitch: layer.pitch, stagger: layer.stagger, angle: layer.angle, hand: fallbackAngle.turned, following: following, crowding: layer.crowding, middle: 0.5, reach: 4,
            tone: SIMD4(-weights, 0), ground: 1, slack: 0, interval: 0, level: 0)
        return following > 0 || layer.crowding != .zero ? imaging_stripe_field(rows: rows, motion: motion_field()) : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HatchedLines {
    public static func engraving(spacing: Float, ink: Color, paper: Color) -> Self {
        let layers = [Hatch_layer.engraved, .engravedCrossing].map { layer in
            var spaced = layer
            spaced.spacing = spacing
            return spaced
        }
        return Self(layers: layers, ink: ink, paper: paper, orientationStrength: 0)
    }
}

extension Hatch_layer { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension Angle { internal var turned: Float { radians.isFinite ? Float(radians.truncatingRemainder(dividingBy: 2 * .pi)) : 0 } }

extension Float { fileprivate func share(or neutral: Float) -> Float { isFinite ? simd_clamp(self, 0, 1) : neutral } }

extension EffectContext {
    internal var pixelScale: Float { Float(1 / pixelLength) }

    internal func working(for picture: any MTLTexture) -> PixelColorSpace { destination.stored(in: picture.pixelFormat).linear }

    internal func light(_ color: Color, in space: PixelColorSpace) -> SIMD4<Float> {
        let light = Self.convertLinearDisplayP3(resolveRGBA(color), to: space)
        return light * SIMD4(light.w, light.w, light.w, 1)
    }
}
