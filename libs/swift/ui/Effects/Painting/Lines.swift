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

@MemberwiseInit(.public) public struct Contours: ComputeEffect {
    public var width: EffectLength
    public var threshold: Float
    public var softness: Float = 0.014
    public var coherence: Float = 0.5
    public var smoothing: EffectLength = 1.575
    public var fill: Float = 0
    public var ink: Color = .black
    public var paper: Color = .white
    public var form: (any MTLTexture)? = nil

    public var authoredColors: Set<Color> { [ink, paper] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let working = frame.context.working(for: source)
        let lines = imaging_coherent_lines(
            ink: frame.context.light(ink, in: working), paper: frame.context.light(paper, in: working), light: .init(working.gamut.luminanceWeights),
            width: simd_clamp(frame.pixels(width), 0.25, Float(max(source.width, source.height))), threshold: threshold, softness: softness, coherence: coherence, fill: fill,
            structure: imaging_structure(deviation: frame.pixels(smoothing)))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(lines.plan(of: input, along: form, into: output))]
        }
    }
}

@MemberwiseInit(.public) public struct HatchedLines: RenderedEffect {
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
    public var ink: Color = .black
    public var paper: Color = .white
    public var hand: Angle = .zero
    public var following: Float = 1
    public var smoothing: EffectLength = 1.575
    public var subject: Subject? = nil
    public var relief: Hatch_relief = hatch_relief_height
    public var map: Image? = nil
    public var bend: Float = 0
    public var toning: Float = 0
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { subject?.motion == nil ? [] : .clock }
    public var authoredColors: Set<Color> { [ink, paper] }

    private var isStraight: Bool { (following == 0 || layers.isEmpty) && subject == nil && layers.allSatisfy { layer in layer.crowding == .zero } }

    private var failure: InlinePass.Requirement? {
        let isDrawable = layers.count <= Int(hatch_most_layers) && layers.allSatisfy { layer in layer.spacing > 0 && layer.pitch > 0 }
        return isDrawable ? isStraight ? nil : .textureInputs : .refused(.unmet(.parameters))
    }

    private func record(scale: Float = 1, ink: SIMD4<Float> = .zero, paper: SIMD4<Float> = .zero, weights: SIMD3<Float> = .zero) -> ImagingLayout.Hatching {
        ImagingLayout.Hatching(
            ink: ink, paper: paper, luminance: .init(weights), hand: Float(hand.radians), following: layers.isEmpty ? 0 : following, toning: toning, bend: scale * bend, relief: relief,
            layers: UInt32(clamping: layers.count), seed: seed)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        EffectDraw(
            PictureFunction.hatching, record(), payload: Data(elements: layers), colors: [ink, paper].map(frame.context.resolveRGBA), images: [map], inlineFailure: failure)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        return try isStraight
            ? draw(in: frame).encode(source: source, destination: textures.destination, in: frame, into: &graph, image: textures.image)
            : EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in try solved(input, into: output, by: textures, weighed: frame.context.working(for: source), in: frame, &graph)
            }
    }

    private func solved(
        _ input: any MTLTexture, into output: any MTLTexture, by textures: EffectTextures, weighed working: PixelColorSpace, in frame: EffectFrame, _ graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let (context, subject) = (frame.context, subject ?? Subject())
        let scale = Float(1 / context.pixelLength)
        let layers = layers.map { layer in layer.spaced(max(1, scale * layer.spacing)) }
        let record = record(scale: scale, ink: context.light(ink, in: working), paper: context.light(paper, in: working), weights: working.gamut.luminanceWeights)
        let own: [imaging_hatching_role: (any MTLTexture)?] = [.picture: input, .relief: textures.picture, .motion: subject.motion?.picture]
        let pictures = subject.pictures.merging(own.compactMapValues(\.self)) { _, own in own }
        func plan(_ step: SimulationStep, into drawing: any MTLTexture, on stream: Pass.Plan.Stream? = nil) throws(RenderingError) -> Pass.Plan {
            try record.plan(
                of: pictures, in: layers, over: subject.grounds, along: imaging_structure(deviation: frame.pixels(smoothing)), moving: subject.motion?.field ?? motion_field(), slack: subject.slack,
                interval: Float(step.seconds), into: drawing, on: stream, step: stream.map { _ in step.index })
        }
        switch subject.motion {
        case nil: return [.plan(try plan(.first, into: output))]
        case .some:
            let drawn = try textures.streamed(Self.self, for: (input.pixelFormat, layers.map(\.spacing)), like: input, by: subject.clock, in: frame, into: &graph) {
                step, picture, stream throws(RenderingError) in try plan(step, into: picture, on: stream)
            }
            return try ImagePresentation.copy(drawn, into: output)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HatchedLines {
    public static func engraving(spacing: Float, ink: Color = .black, paper: Color = .white) -> Self {
        Self(layers: [Hatch_layer.engraved, .engravedCrossing].map { layer in layer.spaced(spacing) }, ink: ink, paper: paper, following: 0)
    }
}

extension Hatch_layer {
    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }

    fileprivate func spaced(_ spacing: Float) -> Self {
        var layer = self
        layer.spacing = spacing
        return layer
    }
}

extension EffectFrame { fileprivate func pixels(_ length: EffectLength) -> Float { Float(max(0, points(length)) / Double(context.pixelLength)) } }

extension EffectContext {
    internal func working(for picture: any MTLTexture) -> PixelColorSpace { destination.stored(in: picture.pixelFormat).linear }

    internal func straight(_ color: Color, in space: PixelColorSpace) -> SIMD4<Float> { Self.convertLinearDisplayP3(resolveRGBA(color), to: space) }

    internal func light(_ color: Color, in space: PixelColorSpace) -> SIMD4<Float> {
        let light = straight(color, in: space)
        return light * SIMD4(light.w, light.w, light.w, 1)
    }
}
