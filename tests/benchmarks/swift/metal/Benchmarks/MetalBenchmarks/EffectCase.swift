internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

internal struct EffectCase: Sendable {
    internal enum Clock: Sendable {
        case alternating
        case running

        fileprivate func time(at step: Int) -> Double {
            switch self {
            case .alternating: 0.5 + 0.75 * Double(step % 2)
            case .running: Double(step) / 60
            }
        }
    }

    fileprivate let name: String
    fileprivate let tags: [String: String]
    fileprivate let subject: Subject
    fileprivate let clock: Clock
    fileprivate let answer: @Sendable (_ source: Picture, _ output: Picture) -> [Claim]
    fileprivate let prepare: @Sendable (SharedSurfaces) throws(RenderingError) -> (effects: [any ComputeEffect], picture: (any MTLTexture)?)
}

extension EffectCase {
    internal init<Drawn: ComputeEffect>(
        _ effects: [Drawn], _ tags: [String: String] = [:], over subject: Subject = .photograph, at clock: Clock = .alternating,
        reading picture: @escaping @Sendable (SharedSurfaces) throws(RenderingError) -> (any MTLTexture)? = { _ in nil }, answer: @escaping @Sendable (_ source: Picture, _ output: Picture) -> [Claim]
    ) {
        self.init(name: encodeName(Drawn.self), tags: tags, subject: subject, clock: clock, answer: answer) { surfaces throws(RenderingError) in (effects, try picture(surfaces)) }
    }

    internal init(
        _ effect: some ComputeEffect, _ tags: [String: String] = [:], over subject: Subject = .photograph, at clock: Clock = .alternating,
        reading picture: @escaping @Sendable (SharedSurfaces) throws(RenderingError) -> (any MTLTexture)? = { _ in nil }, answer: @escaping @Sendable (_ source: Picture, _ output: Picture) -> [Claim]
    ) { self.init([effect], tags, over: subject, at: clock, reading: picture, answer: answer) }

    internal init<Drawn: ComputeEffect>(
        _ tags: [String: String] = [:], over subject: Subject = .photograph, at clock: Clock = .alternating, answer: @escaping @Sendable (_ source: Picture, _ output: Picture) -> [Claim],
        make: @escaping @Sendable (SharedSurfaces) throws(RenderingError) -> Drawn
    ) { self.init(name: encodeName(Drawn.self), tags: tags, subject: subject, clock: clock, answer: answer) { surfaces throws(RenderingError) in ([try make(surfaces)], nil) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func encodeName(_ type: Any.Type) -> String { String(reflecting: type).split(separator: ".").dropFirst().joined(separator: ".") + ".encode" }

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerEffects(_ cases: [EffectCase]) {
    cases.forEach { row in
        registerMetalWorkload(row.name, tags: row.tags) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution, of: row.subject)
            let (effects, picture) = try row.prepare(surfaces)
            let sessions = effects.map { _ in ComputeEffectSession(device: surfaces.device) }
            let frame = EffectFrame(covering: surfaces.output)
            return Workload(from: surfaces.natural, into: surfaces.output, answer: row.answer) { source, step, graph throws(RenderingError) in
                let textures = EffectTextures(source: source, picture: picture, destination: surfaces.output, session: sessions[cycling: step])
                try effects[cycling: step].encode(textures, in: frame.at(row.clock.time(at: step)), into: &graph)
            }
        }
    }
}
