internal import Color
internal import CoreGraphics
internal import Foundation
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct StructureTensor: Equatable, Sendable {
    public var coherence: Float = 0.5
    public var baseSigma: Float = 0.65
    public var coherenceScale: Float = 1.85

    fileprivate var share: Float { coherence.share(or: 0.5) }

    fileprivate func record(scale: Float) -> imaging_structure { imaging_structure(deviation: scale * (max(0, baseSigma) + max(0, coherenceScale) * share)) }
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
            let tensor = try graph.effectTexture(like: input, format: .rgba16Float, label: "Lines.StructureTensor")
            return [
                .plan(structure.record(scale: scale).plan(of: [.picture: input], into: tensor)),
                Pass("imaging_line_response", bindings: Pass.bindings([response, input, tensor], buffers: [record]), library: .imaging),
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

    @MemberwiseInit(.public) public struct Subject: Equatable, Sendable {
        public var pictures: [imaging_hatching_role: any MTLTexture] = [:]
        public var grounds: [(form: (any MTLTexture)?, area: (any MTLTexture)?)] = []
        public var motion: (picture: any MTLTexture, field: motion_field)? = nil
        public var slack: Float = 0.5
        public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)

        private var held: [ObjectIdentifier?] { (grounds.flatMap { ground in [ground.form, ground.area] } + [motion?.picture]).map { picture in picture.map { ObjectIdentifier($0) } } }

        public static func == (left: Self, right: Self) -> Bool {
            left.pictures.mapValues { ObjectIdentifier($0) } == right.pictures.mapValues { ObjectIdentifier($0) } && left.held == right.held
                && identical(left.motion?.field ?? motion_field(), right.motion?.field ?? motion_field()) && (left.slack, left.clock) == (right.slack, right.clock)
        }
    }

    public var layers: [Hatch_layer]
    public var ink: Color
    public var paper: Color
    public var fallbackAngle: Angle = .zero
    public var orientationStrength: Float = 1
    public var structure: StructureTensor = StructureTensor()
    public var subject: Subject? = nil
    public var relief: Relief = .height
    public var map: Image? = nil
    public var bend: Float = 0
    public var toning: Float = 0
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { subject?.motion == nil ? [] : .clock }
    public var authoredColors: Set<Color> { [ink, paper] }

    private var following: Float { layers.isEmpty ? 0 : orientationStrength.share(or: 1) }
    private var isStraight: Bool { following == 0 && subject == nil && layers.allSatisfy { layer in layer.crowding == .zero } }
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
            input, output, graph throws(RenderingError) in try solved(from: input, into: output, by: textures, in: frame.context, for: source, &graph)
        }
    }

    private func solved(
        from input: any MTLTexture, into output: any MTLTexture, by textures: EffectTextures, in context: EffectContext, for source: any MTLTexture, _ graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let (scale, working, subject) = (context.pixelScale, context.working(for: source), subject ?? Subject())
        let layers = layers.map { layer in
            var scaled = layer
            scaled.spacing = max(1, scale * layer.spacing)
            return scaled
        }
        let record = record(scale: scale, ink: context.light(ink, in: working), paper: context.light(paper, in: working), weights: working.gamut.luminanceWeights)
        let own: [imaging_hatching_role: (any MTLTexture)?] = [.picture: input, .relief: textures.picture, .motion: subject.motion?.picture]
        let pictures = subject.pictures.merging(own.compactMapValues(\.self)) { _, own in own }
        func plan(into drawing: any MTLTexture, at step: SimulationStep = .first, on stream: Pass.Plan.Stream? = nil) throws(RenderingError) -> Pass.Plan {
            try record.plan(
                of: pictures, in: layers, over: subject.grounds, along: structure.record(scale: scale), moving: subject.motion?.field ?? motion_field(), slack: subject.slack,
                interval: Float(step.seconds), into: drawing, on: stream, step: stream.map { _ in step.index })
        }
        func plan(of step: SimulationStep, on pictures: StreamedPictures) throws(RenderingError) -> Pass.Plan { try plan(into: step.states(in: pictures.shown).after, at: step, on: pictures.stream) }
        switch subject.motion {
        case nil: return [.plan(try plan(into: output))]
        case .some:
            let (streamed, last, share) = try textures.session.evolve(
                Self.self, for: (input.pixelFormat, layers.map(\.spacing)), over: [input.width, input.height], clock: subject.clock, to: context.time, into: &graph,
                make: { allocator throws(RenderingError) in try StreamedPictures(like: input, by: allocator) { step, pictures throws(RenderingError) in try plan(of: step, on: pictures) } },
                step: { pictures, step, graph throws(RenderingError) in _ = try graph.encode(plan(of: step, on: pictures)) })
            return try ImagePresentation.copy(streamed.picture(at: last, share: share), into: output)
        }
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
