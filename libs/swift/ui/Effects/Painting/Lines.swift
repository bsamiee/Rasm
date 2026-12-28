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
    public var ink: EffectColor = .black
    public var paper: EffectColor = .white
    public var form: (any MTLTexture)? = nil

    public var authoredColors: [EffectColor] { [ink, paper] }

    private func lines(in frame: EffectFrame, over working: PixelColorSpace = .extendedLinearSRGB) -> imaging_coherent_lines {
        imaging_coherent_lines(
            ink: frame.context.light(ink, in: working), paper: frame.context.light(paper, in: working), light: .init(working.gamut.luminanceWeights), width: frame.pixels(width), threshold: threshold,
            softness: softness, coherence: coherence, fill: fill, structure: imaging_structure(deviation: frame.pixels(smoothing)))
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { lines(in: frame).refusals }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let lines = lines(in: frame, over: frame.context.working(for: source)).held
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(lines.plan(of: input, along: form, into: output))]
        }
    }
}

@MemberwiseInit(.public) public struct RowGuides: Equatable, Sendable {
    public var pictures: [imaging_guide: any MTLTexture] = [:]
    public var motion: motion_field = motion_field()
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)

    internal var drivers: EffectDriver { pictures[.motion] == nil ? [] : .clock }

    public static func == (left: Self, right: Self) -> Bool {
        left.pictures.mapValues { ObjectIdentifier($0) } == right.pictures.mapValues { ObjectIdentifier($0) } && (left.motion, left.clock) == (right.motion, right.clock)
    }

    internal func course(_ course: imaging_course, at step: SimulationStep) -> imaging_course {
        var course = course
        (course.interval, course.motion) = (Float(step.seconds), motion)
        return course
    }

    internal func passes<each Key: Hashable & Sendable>(
        _ owner: Any.Type, for key: (repeat each Key), of input: any MTLTexture, into output: any MTLTexture, by textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph,
        _ plan: (SimulationStep, any MTLTexture, Pass.Plan.Stream?) throws(RenderingError) -> Pass.Plan
    ) throws(RenderingError) -> [Pass] {
        switch pictures[.motion] {
        case nil: return [.plan(try plan(.first, output, nil))]
        case .some:
            let drawn = try textures.streamed(owner, for: key, like: input, by: clock, in: frame, into: &graph) { step, picture, stream, _, _ throws(RenderingError) in try plan(step, picture, stream)
            }
            return try ImagePresentation.copy(drawn.picture, into: output)
        }
    }
}

@MemberwiseInit(.public) public struct HatchedLines: RenderedEffect, Simulated {
    public var layers: [Hatch_layer]
    public var ink: EffectColor = .black
    public var paper: EffectColor = .white
    public var course: imaging_course = .form()
    public var guides: RowGuides = RowGuides()
    public var grounds: [(form: (any MTLTexture)?, area: (any MTLTexture)?)] = []
    public var relief: Hatch_relief = hatch_relief_height
    public var map: Image? = nil
    public var bend: Float = 0
    public var toning: Float = 0
    public var seed: UInt32 = 0

    public var clock: SimulationClock { guides.clock }
    public var drivers: EffectDriver { guides.drivers }
    public var authoredColors: [EffectColor] { [ink, paper] }

    private var isStraight: Bool { (course.following == 0 || layers.isEmpty) && guides.pictures.isEmpty && grounds.isEmpty && layers.allSatisfy { layer in layer.crowding == .zero } }

    private var failure: RenderingError? { layers.count > Int(hatch_most_layers) ? .unmet(.capacity(layers.count, limit: Int(hatch_most_layers))) : isStraight ? nil : .textureInputs }

    public static func == (left: Self, right: Self) -> Bool {
        func held(_ lines: Self) -> [ObjectIdentifier?] { lines.grounds.flatMap { ground in [ground.form, ground.area] }.map { picture in picture.map { ObjectIdentifier($0) } } }
        return (left.layers, left.ink, left.paper, left.course, left.guides) == (right.layers, right.ink, right.paper, right.course, right.guides) && held(left) == held(right)
            && (left.relief, left.map, left.bend, left.toning, left.seed) == (right.relief, right.map, right.bend, right.toning, right.seed)
    }

    private func record(scale: Float = 1, ink: SIMD4<Float> = .zero, paper: SIMD4<Float> = .zero, weights: SIMD3<Float> = .zero) -> ImagingLayout.Hatching {
        ImagingLayout.Hatching(
            ink: ink, paper: paper, luminance: .init(weights), course: course, toning: toning, bend: scale * bend, relief: relief, layers: UInt32(clamping: layers.count), seed: seed)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        EffectDraw(record(), payload: RecordRows(layers), colors: [ink, paper].map { color in color.displayP3(in: frame.context) }, picture: map.map(FieldPicture.image), refusal: failure)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        return try isStraight
            ? draw(in: frame).encode(textures, in: frame, into: &graph)
            : EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let (context, working) = (frame.context, frame.context.working(for: source))
                let scale = Float(1 / context.pixelLength)
                let layers = layers.map(\.held).map { layer in layer.spaced(max(1, scale * layer.spacing)) }
                let record = record(scale: scale, ink: context.light(ink, in: working), paper: context.light(paper, in: working), weights: working.gamut.luminanceWeights).held
                let own: [imaging_hatching_role: (any MTLTexture)?] = [.picture: input, .relief: textures.picture]
                return try guides.passes(Self.self, for: (input.pixelFormat, layers.map(\.spacing)), of: input, into: output, by: textures, in: frame, into: &graph) {
                    step, drawing, stream throws(RenderingError) in
                    var record = record
                    record.course = guides.course(course, at: step)
                    return try record.plan(of: own.compactMapValues(\.self), led: guides.pictures, in: layers, over: grounds, into: drawing, on: stream, step: stream.map { _ in step.index })
                }
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HatchedLines {
    public static func engraving(spacing: Float, ink: EffectColor = .black, paper: EffectColor = .white) -> Self {
        Self(layers: [Hatch_layer.engraved, .engravedCrossing].map { layer in layer.spaced(spacing) }, ink: ink, paper: paper, course: .form(following: 0))
    }
}

extension Hatch_layer {
    fileprivate func spaced(_ spacing: Float) -> Self {
        var layer = self
        layer.spacing = spacing
        return layer
    }
}

extension EffectFrame { fileprivate func pixels(_ length: EffectLength) -> Float { Float(points(length) / Double(context.pixelLength)) } }

extension EffectContext {
    internal func working(for picture: any MTLTexture) -> PixelColorSpace { destination.stored(in: picture.pixelFormat).linear }

    internal func straight(_ color: EffectColor, in space: PixelColorSpace) -> SIMD4<Float> { Self.convertLinearDisplayP3(color.displayP3(in: self), to: space) }

    internal func light(_ color: EffectColor, in space: PixelColorSpace) -> SIMD4<Float> {
        let light = straight(color, in: space)
        return light * SIMD4(light.w, light.w, light.w, 1)
    }
}
