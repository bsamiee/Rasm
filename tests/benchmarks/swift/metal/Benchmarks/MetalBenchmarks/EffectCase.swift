internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

internal struct EffectCase: Sendable {
    fileprivate struct Drawing: Sendable {
        let encode: @Sendable (_ source: any MTLTexture, _ surfaces: SharedSurfaces, _ context: EffectContext, _ session: ComputeEffectSession, _ graph: inout PassGraph) throws(RenderingError) -> Void
    }

    fileprivate let name: String
    fileprivate let tags: [String: String]
    fileprivate let subject: Subject
    fileprivate let answer: @Sendable (_ source: Picture, _ output: Picture) -> [Claim]
    fileprivate let prepare: @Sendable (SharedSurfaces) throws(RenderingError) -> Drawing

    internal init<Drawn: ComputeEffect>(
        _ tags: [String: String] = [:], over subject: Subject = .photograph, answer: @escaping @Sendable (_ source: Picture, _ output: Picture) -> [Claim],
        make: @escaping @Sendable (SharedSurfaces) throws(RenderingError) -> Drawn
    ) {
        (name, self.tags, self.subject, self.answer) = (encodeName(Drawn.self), tags, subject, answer)
        prepare = { surfaces throws(RenderingError) in
            let effect = try make(surfaces)
            return Drawing { source, surfaces, context, session, graph throws(RenderingError) in
                try effect.encode(EffectTextures(source: source, destination: surfaces.output, session: session), in: EffectFrame(covering: surfaces.output, context: context), into: &graph)
            }
        }
    }

    internal init(_ effect: some ComputeEffect, _ tags: [String: String] = [:], over subject: Subject = .photograph, answer: @escaping @Sendable (_ source: Picture, _ output: Picture) -> [Claim]) {
        self.init(tags, over: subject, answer: answer) { _ in effect }
    }

    internal init<Drawn: DrawnEffect>(
        _ effect: Drawn, _ tags: [String: String] = [:], reading image: @escaping @Sendable (SharedSurfaces) throws(RenderingError) -> any MTLTexture,
        answer: @escaping @Sendable (_ source: Picture, _ output: Picture) -> [Claim]
    ) {
        (name, self.tags, subject, self.answer) = (encodeName(Drawn.self), tags, .photograph, answer)
        prepare = { surfaces throws(RenderingError) in
            let read = try image(surfaces)
            return Drawing { source, surfaces, context, session, graph throws(RenderingError) in
                try effect.encode(
                    EffectTextures(source: source, picture: read, destination: surfaces.output, session: session), in: EffectFrame(covering: surfaces.output, context: context), into: &graph)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func encodeName(_ type: Any.Type) -> String { String(reflecting: type).split(separator: ".").dropFirst().joined(separator: ".") + ".encode" }

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerEffects(_ cases: [EffectCase]) {
    cases.forEach { row in
        registerMetalWorkload(row.name, tags: row.tags) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution, of: row.subject)
            let drawing = try row.prepare(surfaces)
            let session = ComputeEffectSession(device: surfaces.device)
            return Workload(from: surfaces.natural, into: surfaces.output, answer: row.answer) { source, step, graph throws(RenderingError) in
                try drawing.encode(source, surfaces, EffectContext(time: Double(step % surfaces.natural.count) * 0.75 + 0.5), session, &graph)
            }
        }
    }
}
