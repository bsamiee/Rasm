@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol Simulated {
    var clock: SimulationClock { get }
    var drivers: EffectDriver { get }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [(field: Field, share: Float)] { fileprivate var mixed: Field { dropFirst().reduce(self[0].field) { shown, next in shown.combined(.over, with: next.field, share: next.share) } } }

extension EffectFrame {
    internal var inClip: Self { context.overlap == nil ? self : with { frame in (frame.context.time, frame.context.overlap) = (context.looped(context.time), nil) } }

    fileprivate func parts(of effect: Any, reading textures: EffectTextures) -> [(textures: EffectTextures, frame: Self, share: Float)] {
        let clock = (effect as? any Simulated).flatMap { simulated in simulated.drivers.contains(.clock) ? simulated.clock : nil }
        switch (clock, context.loop) {
        case (let clock?, let seconds?) where context.overlap == nil && seconds > 0:
            let overlap = min(max(clock.loopOverlap, 0), seconds)
            let turn = (context.time / seconds).rounded(.down)
            let left = seconds * (turn + 1) - context.time
            return (left < overlap ? [turn, turn + 1] : [turn]).map { part in
                let shift = seconds * part - overlap
                return (
                    textures.with { held in held.session = textures.session.apart(Int(part), by: shift) },
                    with { frame in (frame.context.time, frame.context.overlap) = (context.time - shift, overlap) }, part == turn ? 1 : Float(1 - left / overlap).eased
                )
            }
        case (.some, _): return [(textures, self, 1)]
        case (nil, _): return [(textures, inClip, 1)]
        }
    }
}

extension FieldSource {
    internal func looped(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        try frame.parts(of: self, reading: textures).map { part throws(RenderingError) in (field: try field(reading, of: part.textures, in: part.frame, into: &graph), share: part.share) }.mixed
    }
}

extension PassGraph {
    internal mutating func looped(_ effect: some ComputeEffect, _ textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) {
        let parts = frame.parts(of: effect, reading: textures)
        switch parts.count {
        case 1: try effect.encode(parts[0].textures, in: parts[0].frame, into: &self)
        default:
            let drawn = try parts.map { part throws(RenderingError) in
                let picture = try effectTexture(like: textures.destination, label: "Effects.Loop")
                try effect.encode(part.textures.with { held in held.destination = picture }, in: part.frame, into: &self)
                return (field: Field.picture(.texture(picture), sampling: .nearest), share: part.share)
            }
            try encode(Pass.fields([FieldTarget(drawn.mixed, into: textures.destination)], over: FieldBox(SIMD2(1, 1))).passes)
        }
    }
}
