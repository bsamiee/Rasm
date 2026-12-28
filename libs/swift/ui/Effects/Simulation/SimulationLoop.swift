internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

internal protocol Paced { var pace: SimulationClock? { get } }

internal protocol Simulated: Paced { var clock: SimulationClock { get } }

internal struct LoopPart: Sendable {
    let frame: EffectFrame
    let turn: Int
    let shift: Double
    let share: Float

    fileprivate func textures(_ textures: EffectTextures) -> EffectTextures { textures.with { held in held.session = textures.session.apart(turn, by: shift) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Simulated { var pace: SimulationClock? { clock } }

extension Reaction: Simulated {}
extension Waves: Simulated {}
extension ParticleSystem: Simulated {}
extension Ribbons: Simulated {}
extension TrailAgents: Simulated {}
extension LiquidParticles: Simulated {}

extension RowGuides: Paced { var pace: SimulationClock? { pictures[.motion].map { _ in clock } } }
extension Mosaic: Paced { var pace: SimulationClock? { guides.pace } }
extension GlyphMosaic: Paced { var pace: SimulationClock? { guides.pace } }
extension HatchedLines: Paced { var pace: SimulationClock? { guides.pace } }
extension Painting: Paced { var pace: SimulationClock? { motion.map { _ in clock } } }
extension Stipple: Paced {}

extension EffectContext { internal var turn: Int? { overlap == nil ? loop.flatMap { seconds in seconds > 0 ? Int((time / seconds).rounded(.down)) : nil } : nil } }

extension EffectFrame {
    internal var inClip: Self { context.overlap == nil ? self : with { frame in (frame.context.time, frame.context.overlap) = (context.looped(context.time), nil) } }

    fileprivate func whole(for effect: Any) -> Self { (effect as? any Paced)?.pace == nil ? inClip : self }

    fileprivate func parts(of effect: Any) -> [LoopPart] {
        switch ((effect as? any Paced)?.pace, context.loop, context.turn) {
        case (let pace?, let seconds?, let turn?):
            let overlap = min(max(pace.loopOverlap, 0), seconds)
            let left = seconds * Double(turn + 1) - context.time
            func part(_ turn: Int, share: Double) -> LoopPart {
                let shift = seconds * Double(turn) - overlap
                let frame = with { frame in (frame.context.time, frame.context.overlap) = (context.time - shift, overlap) }
                return LoopPart(frame: frame, turn: turn, shift: shift, share: Float(share).eased)
            }
            return [part(turn, share: 1)] + (left < overlap ? [part(turn + 1, share: 1 - left / overlap)] : [])
        case (nil, _, _), (_, nil, _), (_, _, nil): return []
        }
    }
}

extension FieldSource {
    internal func looped(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let parts = try frame.parts(of: self).map { part throws(RenderingError) in (field: try field(reading, of: part.textures(textures), in: part.frame, into: &graph), share: part.share) }
        return switch (parts.first, parts.dropFirst().first) {
        case (nil, _): try field(reading, of: textures, in: frame.whole(for: self), into: &graph)
        case (let shown?, nil): shown.field
        case (let shown?, let next?): shown.field.combined(.over, with: next.field, share: next.share)
        }
    }
}

extension PassGraph {
    internal mutating func looped(_ effect: some ComputeEffect, _ textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) {
        let parts = frame.parts(of: effect)
        switch (parts.first, parts.dropFirst().first) {
        case (nil, _): try effect.encode(textures, in: frame.whole(for: effect), into: &self)
        case (let shown?, nil): try effect.encode(shown.textures(textures), in: shown.frame, into: &self)
        case (.some, let next?):
            let drawn = try parts.map { part throws(RenderingError) in
                let picture = try effectTexture(like: textures.destination, label: "Effects.Loop")
                try effect.encode(part.textures(textures).with { held in held.destination = picture }, in: part.frame, into: &self)
                return Field.picture(.texture(picture), sampling: .nearest)
            }
            let mixed = drawn[0].combined(.over, with: drawn[1], share: next.share)
            try encode(Pass.fields([FieldTarget(mixed, into: textures.destination)], over: FieldBox(SIMD2(1, 1))).passes)
        }
    }
}
