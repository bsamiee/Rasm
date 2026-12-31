internal import Color
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
internal import SwiftUI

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
    public var authoredColors: [EffectColor] { [ink, paper] + (form?.authoredColors ?? []) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { lines(in: frame).refusals }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let lines = lines(in: frame, over: frame.context.working(for: source)).held
        let form = try graph.texture(laying: form?.holding(.data), over: textures, in: frame)
        try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in [.plan(lines.plan(of: input, along: form, into: output))] }
    }

    private func lines(in frame: EffectFrame, over working: PixelColorSpace = .extendedLinearSRGB) -> imaging_coherent_lines {
        imaging_coherent_lines(
            ink: frame.context.light(ink, in: working), paper: frame.context.light(paper, in: working), light: .init(working.gamut.luminanceWeights), width: Float(frame.pixels(width)),
            threshold: threshold, softness: softness, coherence: coherence, fill: fill, structure: imaging_structure(deviation: Float(frame.pixels(smoothing))), origin: .init(), whole: .init())
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct RowGuides: Equatable, Sendable {
    public var pictures: [imaging_guide: FieldPicture] = [:]
    public var motion: shading_motion_field = shading_motion_field()
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)

    var drivers: EffectDriver { pictures.values.drivers.union(pictures[.motion] == nil ? [] : .clock) }
    var authoredColors: [EffectColor] { pictures.values.authoredColors }

    func course(_ course: imaging_course, at step: SimulationStep) -> imaging_course {
        var course = course
        (course.interval, course.motion) = (Float(step.seconds), motion)
        return course
    }

    func passes<Own>(
        _ owner: Any.Type, for key: ComputeEffectSession.Identity, of input: any MTLTexture, into output: any MTLTexture, by textures: EffectTextures, in frame: EffectFrame,
        into graph: inout PassGraph, reading own: (EffectFrame, inout PassGraph) throws(RenderingError) -> Own,
        _ plan: (_ step: SimulationStep, _ led: [imaging_guide: any MTLTexture], _ own: Own?, _ picture: any MTLTexture, Pass.Plan.Stream?) throws(RenderingError) -> Pass.Plan
    ) throws(RenderingError) -> [Pass] {
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> (led: [imaging_guide: any MTLTexture], own: Own) {
            (led: try graph.textures(of: pictures, over: textures, in: frame) { guide in .map(atAnySize: guide == .motion) }, own: try own(frame, &graph))
        }
        let moving = pictures[.motion].map { _ in clock }
        return try textures.passes(owner, for: key, of: input, into: output, by: moving, reading: read(in:_:), in: frame, into: &graph) { step, given, picture, stream throws(RenderingError) in
            try plan(step, given?.led ?? pictures.mapValues { _ in input }, given?.own, picture, stream)
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct HatchedLines: RenderedEffect, LayerEffect, Simulated {
    private struct Read {
        let relief: (any MTLTexture)?
        let grounds: [(form: (any MTLTexture)?, area: (any MTLTexture)?)]
    }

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
    public var relief: imaging_hatch_relief = .height
    public var map: FieldPicture? = nil
    public var bend: Float = 0
    public var toning: Float = 0
    public var seed: UInt32 = 0

    public var clock: SimulationClock { guides.clock }
    private var inputs: [FieldPicture] { (grounds.flatMap { ground in [ground.form, ground.area] } + [map]).compactMap(\.self) }
    public var authoredColors: [EffectColor] { [ink, paper] + inputs.authoredColors + guides.authoredColors }
    public var drivers: EffectDriver { [inputs.drivers, guides.drivers] }

    private var isStraight: Bool {
        let isEven = layers.allSatisfy { layer in layer.crowding == .zero }
        return (course.following == 0 || layers.isEmpty) && guides.pictures.isEmpty && grounds.isEmpty && isEven
    }

    private var excess: RenderingError? {
        let limits = 0...Int(imaging_hatch_most_layers)
        let crowded: RenderingError.Refusal? = .count(layers.count, within: limits, at: "layers") ?? .count(grounds.count, within: limits, at: "grounds")
        return crowded.map(RenderingError.refused)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        EffectDraw(
            record(), payload: RecordRows(layers), palette: [ink, paper].map { color in color.resolved(in: frame.context) }, picture: map?.holding(.data),
            refusal: excess ?? (isStraight ? nil : .textureInputs))
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try excess?.raise()
        try isStraight ? draw(in: frame).encode(textures, in: frame, into: &graph) : guided(textures, in: frame, into: &graph)
    }

    private func guided(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (context, working) = (frame.context, frame.context.working(for: try textures.content()))
        let scale = Float(frame.pixels(1))
        let spaced = layers.map(\.held).map { layer in layer.spaced(max(1, scale * layer.spacing)) }
        let record = record(scale: scale, ink: context.light(ink, in: working), paper: context.light(paper, in: working), weights: working.gamut.luminanceWeights).held
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> Read {
            let relief = try graph.texture(laying: map?.holding(.data), over: textures, in: frame)
            let laid = try grounds.map { ground throws(RenderingError) -> (form: (any MTLTexture)?, area: (any MTLTexture)?) in
                (form: try graph.texture(laying: ground.form?.holding(.data), over: textures, in: frame), area: try graph.texture(laying: ground.area?.holding(.data), over: textures, in: frame))
            }
            return Read(relief: relief, grounds: laid)
        }
        try textures.filter(in: frame, into: &graph) { input, output, graph throws(RenderingError) in
            let standing = Read(relief: map.map { _ in input }, grounds: grounds.map { ground in (form: ground.form.map { _ in input }, area: ground.area.map { _ in input }) })
            let key = ComputeEffectSession.Identity(input.pixelFormat, spaced.map(\.spacing))
            return try guides.passes(Self.self, for: key, of: input, into: output, by: textures, in: frame, into: &graph, reading: read(in:_:)) {
                step, led, own, drawing, stream throws(RenderingError) in
                let own = own ?? standing
                let given: [imaging_hatching_role: (any MTLTexture)?] = [.picture: input, .relief: own.relief]
                var guided = record
                guided.course = guides.course(course, at: step)
                return try guided.plan(of: given.compactMapValues(\.self), led: led, in: spaced, over: own.grounds, into: drawing, on: stream, step: stream.map { _ in step.index })
            }
        }
    }

    private func record(scale: Float = 1, ink: SIMD4<Float> = .zero, paper: SIMD4<Float> = .zero, weights: SIMD3<Float> = .zero) -> imaging_hatching {
        imaging_hatching(ink: ink, paper: paper, luminance: .init(weights), course: course, toning: toning, bend: scale * bend, relief: relief, layers: UInt32(clamping: layers.count), seed: seed)
    }
}

extension HatchedLines {
    public static func engraving(spacing: Float, ink: EffectColor = .black, paper: EffectColor = .white) -> Self {
        Self(layers: [imaging_hatch_layer.engraved, .engraved_crossing].map { layer in layer.spaced(spacing) }, ink: ink, paper: paper, course: .form(following: 0))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_hatch_layer {
    fileprivate func spaced(_ spacing: Float) -> Self {
        var layer = self
        layer.spacing = spacing
        return layer
    }
}
