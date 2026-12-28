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
    public var drivers: EffectDriver { Varying(1, follows: focus?.meters).drivers.union([motion].compactMap(\.self).drivers) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { offset.refusals + (focus?.look.refusals ?? []) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let read: [imaging_color_offset_role: Bool] = [.picture: true, .radius: focus != nil, .motion: motion != nil]
        return try offset.held.plan(size: frame.pixels, reading: .expected(read.filter { _, isRead in isRead }.keys)).reach
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(in: frame, into: &graph)
        let (origin, whole) = frame.part ?? (.init(), .init())
        let blur = try focus.map { focus throws(RenderingError) in
            let depth = try graph.picture(of: focus.meters, over: textures, in: frame)
            let radius = try graph.effectTexture(like: source, format: .r16Float, label: "Effects.ColorOffset.Radius")
            let lens = Defocus(.depth(focus.meters), look: focus.look).record(over: frame.size(of: source), in: frame).held
            return (radius: radius, plan: lens.plan(reading: [.depth: .texture(depth)], from: origin, in: whole, writing: [.radius: .texture(radius)]))
        }
        let moved = try motion.map { motion throws(RenderingError) in try graph.motion(laying: motion, by: offset.motion, over: textures, in: frame) }
        var record = offset
        record.motion = moved?.field ?? offset.motion
        record.focus *= Float(share.value)
        record.trail *= Float(share.value)
        let held = record.held
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in
            let seen: [imaging_color_offset_role: (any MTLTexture)?] = [.picture: input, .radius: blur?.radius, .motion: moved?.picture, .share: share.picture]
            let parted = held.plan(reading: seen.mapValues { texture in texture.map { texture in .texture(texture) } }, from: origin, in: whole, writing: [.shown: .texture(output)])
            return [blur?.plan, parted].compactMap(\.self).map { plan in .plan(plan) }
        }
    }
}
