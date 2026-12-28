internal import Color
internal import CoreGraphics
internal import Encoding
internal import Foundation
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
internal import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Contours: ComputeEffect {
    public var width: EffectLength
    public var threshold: Float
    public var softness: Float = 0.014
    public var coherence: Float = 0.5
    public var smoothing: EffectLength = 1.575
    public var fill: Float = 0
    public var ink: EffectColor = .black
    public var paper: EffectColor = .white
    public var form: FieldPicture? = nil

    public var drivers: EffectDriver { form?.drivers ?? [] }
    public var authoredColors: [EffectColor] { [ink, paper] }

    private func lines(in frame: EffectFrame, over working: PixelColorSpace = .extendedLinearSRGB) -> imaging_coherent_lines {
        imaging_coherent_lines(
            ink: frame.context.light(ink, in: working), paper: frame.context.light(paper, in: working), light: .init(working.gamut.luminanceWeights), width: frame.pixels(width), threshold: threshold,
            softness: softness, coherence: coherence, fill: fill, structure: imaging_structure(deviation: frame.pixels(smoothing)), origin: .init(), whole: .init())
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { lines(in: frame).refusals }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let lines = lines(in: frame, over: frame.context.working(for: source)).held
        let form = try graph.texture(laying: form?.holding(.data), over: textures, in: frame)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(lines.plan(of: input, along: form, into: output))]
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct RowGuides: Equatable, Sendable {
    public var pictures: [imaging_guide: FieldPicture] = [:]
    public var motion: shading_motion_field = shading_motion_field()
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)

    internal var drivers: EffectDriver { pictures.values.drivers.union(pictures[.motion] == nil ? [] : .clock) }

    internal func course(_ course: imaging_course, at step: SimulationStep) -> imaging_course {
        var course = course
        (course.interval, course.motion) = (Float(step.seconds), motion)
        return course
    }

    internal func passes<each Key: Hashable & Sendable>(
        _ owner: Any.Type, for key: (repeat each Key), of input: any MTLTexture, into output: any MTLTexture, by textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph,
        _ plan: (_ step: SimulationStep, _ led: [imaging_guide: any MTLTexture], _ picture: any MTLTexture, Pass.Plan.Stream?) throws(RenderingError) -> Pass.Plan
    ) throws(RenderingError) -> [Pass] {
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_guide: any MTLTexture] {
            try graph.textures(of: pictures, over: textures, in: frame) { guide in .map(atAnySize: guide == .motion) }
        }
        switch pictures[.motion] {
        case nil: return [.plan(try plan(.first, read(in: frame, &graph), output, nil))]
        case .some:
            let drawn = try textures.streamed(owner, for: key, like: input, by: clock, reading: read(in:_:), in: frame, into: &graph) { step, picture, stream, led, _ throws(RenderingError) in
                try plan(step, led ?? pictures.mapValues { _ in input }, picture, stream)
            }
            return try ImagePresentation.copy(drawn.picture, into: output)
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct HatchedLines: RenderedEffect, LayerEffect, Simulated {
    @DefaultedCodable @MemberwiseInit(.public) public struct Ground: Equatable, Sendable {
        public var form: FieldPicture? = nil
        public var area: FieldPicture? = nil
    }

    public var layers: [imaging_hatch_layer]
    public var ink: EffectColor = .black
    public var paper: EffectColor = .white
    public var course: imaging_course = .form()
    public var guides: RowGuides = RowGuides()
    public var grounds: [Ground] = []
    public var relief: imaging_hatch_relief = imaging_hatch_relief_height
    public var map: FieldPicture? = nil
    public var bend: Float = 0
    public var toning: Float = 0
    public var seed: UInt32 = 0

    public var clock: SimulationClock { guides.clock }
    public var drivers: EffectDriver {
        let laid: [FieldPicture?] = grounds.flatMap { ground in [ground.form, ground.area] }
        return EffectDriver([laid.compactMap(\.self).drivers, map?.drivers ?? [], guides.drivers])
    }
    public var authoredColors: [EffectColor] { [ink, paper] }

    private var isStraight: Bool {
        let isEven = layers.allSatisfy { layer in layer.crowding == .zero }
        return (course.following == 0 || layers.isEmpty) && guides.pictures.isEmpty && grounds.isEmpty && isEven
    }

    private var failure: RenderingError? { layers.count > Int(imaging_hatch_most_layers) ? .unmet(.capacity(layers.count, limit: Int(imaging_hatch_most_layers))) : isStraight ? nil : .textureInputs }

    private func record(scale: Float = 1, ink: SIMD4<Float> = .zero, paper: SIMD4<Float> = .zero, weights: SIMD3<Float> = .zero) -> ImagingLayout.Hatching {
        ImagingLayout.Hatching(
            ink: ink, paper: paper, luminance: .init(weights), course: course, toning: toning, bend: scale * bend, relief: relief, layers: UInt32(clamping: layers.count), seed: seed)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        EffectDraw(record(), payload: RecordRows(layers), colors: [ink, paper].map { color in color.displayP3(in: frame.context) }, picture: map?.holding(.data), refusal: failure)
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
                let own: [imaging_hatching_role: (any MTLTexture)?] = [.picture: input, .relief: try graph.texture(laying: map?.holding(.data), over: textures, in: frame)]
                let grounds = try grounds.map { ground throws(RenderingError) in
                    (
                        form: try graph.texture(laying: ground.form?.holding(.data), over: textures, in: frame),
                        area: try graph.texture(laying: ground.area?.holding(.data), over: textures, in: frame)
                    )
                }
                return try guides.passes(Self.self, for: (input.pixelFormat, layers.map(\.spacing)), of: input, into: output, by: textures, in: frame, into: &graph) {
                    step, led, drawing, stream throws(RenderingError) in
                    var record = record
                    record.course = guides.course(course, at: step)
                    return try record.plan(of: own.compactMapValues(\.self), led: led, in: layers, over: grounds, into: drawing, on: stream, step: stream.map { _ in step.index })
                }
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HatchedLines {
    public static func engraving(spacing: Float, ink: EffectColor = .black, paper: EffectColor = .white) -> Self {
        Self(layers: [imaging_hatch_layer.engraved, .engraved_crossing].map { layer in layer.spaced(spacing) }, ink: ink, paper: paper, course: .form(following: 0))
    }
}

extension imaging_guide: @retroactive CodingKeyRepresentable {}

extension imaging_hatch_layer {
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
