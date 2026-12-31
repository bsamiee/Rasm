internal import CoreGraphics
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ColorOffset: ComputeEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Focus: Equatable, Sendable {
        @Init(label: "_") public var meters: Following
        public var look: imaging_defocus = .portrait
    }

    public var offset: imaging_color_offset = .focusPreset
    public var focus: Focus? = nil
    public var motion: FieldPicture? = nil

    public var appliesLimit: Bool { true }
    public var drivers: EffectDriver { (focus?.meters.field.drivers ?? []).union(motion?.drivers ?? []) }
    public var authoredColors: [EffectColor] { (focus?.meters.authoredColors ?? []) + (motion?.authoredColors ?? []) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { offset.refusals + (focus?.look.refusals ?? []) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let read: [imaging_color_offset_role: Bool] = [.picture: true, .radius: focus != nil, .motion: motion != nil]
        return try offset.held.plan(size: frame.pixels, reading: .expected(where: read)).reach
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (origin, whole) = frame.part ?? (.init(), .init())
        try textures.drawing(in: frame, into: &graph) { share, textures, frame, graph throws(RenderingError) in
            let source = try textures.content()
            let blur = try focus.map { focus throws(RenderingError) in
                let depth = try graph.picture(of: focus.meters, over: textures, in: frame)
                let radius = try graph.effectTexture(like: source, format: .r16Float, label: "Effects.ColorOffset.Radius")
                let lens = Defocus(.depth(focus.meters), look: focus.look).record(in: frame.sharing(EffectShare()), source: source).held
                return (radius: radius, plan: lens.plan(reading: [.depth: .texture(depth)], from: origin, in: whole, writing: [.radius: .texture(radius)]))
            }
            let moved = try motion.map { motion throws(RenderingError) in try graph.motion(laying: motion, by: offset.motion, over: textures, in: frame) }
            var record = offset
            (record.motion, record.focus, record.trail) = (moved?.field ?? offset.motion, offset.focus * Float(share.value), offset.trail * Float(share.value))
            let held = record.held
            try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in
                let seen: [imaging_color_offset_role: (any MTLTexture)?] = [.picture: input, .radius: blur?.radius, .motion: moved?.picture, .share: share.picture]
                let parted = held.plan(reading: .pictures(seen), from: origin, in: whole, writing: [.shown: .texture(output)])
                return [blur?.plan, parted].compactMap(\.self).map { plan in .plan(plan) }
            }
        }
    }
}
