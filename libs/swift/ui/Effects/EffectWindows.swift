internal import AsyncAlgorithms
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Encoding
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

protocol SweptEffect: ComputeEffect { func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] }

struct EffectSurvey: Equatable, Sendable {
    let size: SIMD2<Int>
    let halvings: Int
    var isTaken = false

    init(of size: SIMD2<Int>) { (self.size, halvings) = (size, PictureWindows.halvings(of: size)) }

    var small: SIMD2<Int> { pointwiseMax(size &>> SIMD2(repeating: halvings), .one) }
}

struct EffectSweep: Sendable {
    let reach: PictureWindows.Reach
    let encode: @Sendable (EffectTextures, EffectFrame, PictureWindows.Window, inout PassGraph) throws(RenderingError) -> Void
}

private enum Standing<Owner> {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ComputeEffect { func swept(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] { try (self as? any SweptEffect)?.sweeps(in: frame) ?? [] } }

extension EffectFrame {
    var held: EffectSurvey? { survey.flatMap { survey in survey.isTaken ? nil : survey } }

    func covering(_ size: SIMD2<Int>) -> Self { with { frame in frame.raster = size } }

    fileprivate func taking(_ survey: EffectSurvey) -> Self {
        covering(survey.small).with { frame in
            (frame.canvas, frame.survey) = (nil, survey)
            frame.survey?.isTaken = true
        }
    }
}

// --- [STANDING]

extension EffectTextures {
    func standing<Owner, Role: Hashable & Sendable>(_: Owner.Type, _ formats: [Role: MTLPixelFormat], size: SIMD2<Int>, in graph: borrowing PassGraph) throws(RenderingError) -> [Role: any MTLTexture]
    {
        try session.resources(of: Standing<Owner>.self, for: .init(size, formats), in: graph) { allocator throws(RenderingError) in
            try formats.mapKeyedValues { _, format throws(RenderingError) in try allocator.texture(width: size.x, height: size.y, pixelFormat: format, label: "Effects.Standing") }
        }
    }
}

// --- [DRAWING]

extension ComputeEffectSession {
    func submit(_ effect: some ComputeEffect, over picture: ImageTexture?, into frame: ImageFrame, in whole: EffectFrame, at revision: UInt64) async throws(RenderingError) -> GPUSubmission {
        let (ring, output, size) = (frame.queue.ring, frame.texture, frame.texture.extent)
        let survey = EffectSurvey(of: size)
        let held = whole.with { frame in frame.survey = survey }
        let windows = try PictureWindows(dividing: size) { () throws(RenderingError) in try effect.reach(in: held) }

        func drawing(_ label: String, _ encode: (inout PassGraph) throws(RenderingError) -> Void) async throws(RenderingError) -> GPUSubmission {
            try await ring.submit(label: label, pace: frame.pace) { graph throws(RenderingError) in
                try RenderingError.require(graph.historyRevision == revision, .cancelled)
                try encode(&graph)
            }
        }
        func draw(_ window: PictureWindows.Window, sweep: EffectSweep?) async throws(RenderingError) -> GPUSubmission {
            try await drawing(sweep == nil ? "Effects.Window" : "Effects.Sweep") { graph throws(RenderingError) in
                let light = try picture.map { picture throws(RenderingError) in try graph.cut(picture.texture, to: window.drawn) }
                let part = held.part(window)
                switch sweep {
                case let sweep?: try sweep.encode(EffectTextures(source: light, destination: light ?? output, session: self), part, window, &graph)
                case nil:
                    let target = try graph.effectTexture(like: output, size: window.size, label: "Effects.Window", usage: [.shaderRead, .shaderWrite, .renderTarget])
                    try graph.encode(effect, EffectTextures(source: light, destination: target, session: self), in: part)
                    try graph.encode(.copy(from: target, region: window.shown, to: output, at: window.place))
                }
            }
        }
        func tiled() async throws(RenderingError) -> GPUSubmission {
            let seen: ImageTexture? =
                switch picture {
                case let picture?: try await frame.queue.picture(picture, width: survey.small.x, height: survey.small.y, fit: .stretched)
                case nil: nil
                }
            let first = try await drawing("Effects.Survey") { graph throws(RenderingError) in
                let target = try graph.effectTexture(like: output, size: survey.small, label: "Effects.Survey", usage: [.shaderRead, .shaderWrite, .renderTarget])
                try graph.encode(effect, EffectTextures(source: seen?.texture, destination: target, session: self), in: whole.taking(survey))
            }
            var pending = [first]
            pending.reserveCapacity(ring.depth.rawValue)
            func drain(keeping count: Int) async throws(RenderingError) {
                let due = pending.dropLast(count)
                let failure: RenderingError? = await due.async.map { ticket in await RenderingError.failure { () async throws(RenderingError) in _ = try await ticket.completion() } }.reduce(nil) {
                    first, next in first ?? next
                }
                try failure?.raise()
                try RenderingError.checkCancellation()
                pending.removeFirst(due.count)
            }
            do throws(RenderingError) {
                let sweeps: [(PictureWindows, EffectSweep?)] = try effect.swept(in: held).map { sweep in (PictureWindows(dividing: size) { sweep.reach }, sweep) }
                for (parts, sweep) in sweeps + [(windows, nil)] {
                    try await drain(keeping: 0)
                    for window in parts.windows() {
                        try await drain(keeping: ring.depth.rawValue - 1)
                        pending.append(try await draw(window, sweep: sweep))
                    }
                }
                try await drain(keeping: 1)
                try RenderingError.require(ring.historyRevision == revision, .cancelled)
                return try RenderingError.require(pending.last, or: .unmet(.region))
            } catch {
                try await withTaskCancellationShield { () async throws(RenderingError) in try await drain(keeping: 0) }
                throw error
            }
        }
        return try await windows.isWhole
            ? drawing("Effects.Export") { graph throws(RenderingError) in try graph.encode(effect, EffectTextures(source: picture?.texture, destination: output, session: self), in: whole) } : tiled()
    }
}
