internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

internal struct EffectSurvey: Equatable, Sendable {
    private static let longestSide = 1 << 11

    let size: SIMD2<Int>
    let halvings: Int
    var isTaken = false

    init(of size: SIMD2<Int>) { (self.size, halvings) = (size, max(1, Int.bitWidth - ((size.max() - 1) / Self.longestSide).leadingZeroBitCount)) }

    var small: SIMD2<Int> { pointwiseMax(size &>> SIMD2(repeating: halvings), .one) }
}

internal struct EffectSweep: Sendable {
    let reach: PictureWindows.Reach
    let encode: @Sendable (EffectTextures, EffectFrame, PictureWindows.Window, inout PassGraph) throws(RenderingError) -> Void
}

internal protocol SweptEffect: ComputeEffect { func sweeps(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ComputeEffect { internal func swept(in frame: EffectFrame) throws(RenderingError) -> [EffectSweep] { try (self as? any SweptEffect)?.sweeps(in: frame) ?? [] } }

extension EffectFrame {
    internal var held: EffectSurvey? { survey.flatMap { survey in survey.isTaken ? nil : survey } }

    internal func covering(_ size: SIMD2<Int>) -> Self { with { frame in frame.context.pixelLength = bounds.width / CGFloat(size.x) } }

    fileprivate func taking(_ survey: EffectSurvey) -> Self {
        covering(survey.small).with { frame in
            (frame.canvas, frame.survey) = (nil, survey)
            frame.survey?.isTaken = true
        }
    }
}

// --- [STANDING]

private enum Standing<Owner> {}

extension EffectTextures {
    internal func standing<Owner, Role: Hashable & Sendable>(
        _: Owner.Type, _ formats: [Role: MTLPixelFormat], size: SIMD2<Int>, in graph: borrowing PassGraph
    ) throws(RenderingError) -> [Role: any MTLTexture] {
        try session.resources(of: Standing<Owner>.self, for: (size.x, size.y), in: graph) { allocator throws(RenderingError) in
            try formats.mapKeyedValues { _, format throws(RenderingError) in try allocator.texture(width: size.x, height: size.y, pixelFormat: format, label: "Effects.Standing") }
        }
    }
}

// --- [DRAWING]

extension ComputeEffectSession {
    internal func submit(_ effect: some ComputeEffect, over picture: ImageTexture?, into frame: ImageFrame, in whole: EffectFrame) async throws(RenderingError) -> GPUSubmission {
        let (ring, output, size) = (frame.queue.ring, frame.texture, SIMD2(frame.texture.width, frame.texture.height))
        let survey = EffectSurvey(of: size)
        let held = whole.with { frame in frame.survey = survey }
        let windows = try PictureWindows(dividing: size, reading: size.x * size.y > PictureWindows.atOnce ? effect.reach(in: held) : .whole)

        func drawing(_ label: String, _ encode: (inout PassGraph) throws(RenderingError) -> Void) async throws(RenderingError) -> GPUSubmission {
            try await ring.submit(label: label, pace: frame.pace, encode: encode)
        }
        func take() async throws(RenderingError) {
            let seen: ImageTexture? =
                switch picture {
                case let picture?: try await frame.queue.picture(picture, width: survey.small.x, height: survey.small.y, fit: .stretched)
                case nil: nil
                }
            _ = try await drawing("Effects.Survey") { graph throws(RenderingError) in
                let target = try graph.effectTexture(like: output, size: survey.small, label: "Effects.Survey", usage: [.shaderRead, .shaderWrite, .renderTarget])
                try graph.encode(effect, EffectTextures(source: seen?.texture, destination: target, session: self), in: whole.taking(survey))
            }.completion()
        }
        func sweep(_ sweep: EffectSweep) async throws(RenderingError) {
            try await PictureWindows(dividing: size, reading: sweep.reach).windows().async.forEach { window async throws(RenderingError) in
                _ = try await drawing("Effects.Sweep") { graph throws(RenderingError) in
                    let light = try picture.map { picture throws(RenderingError) in try graph.cut(picture.texture, to: window.drawn) }
                    try sweep.encode(EffectTextures(source: light, destination: light ?? output, session: self), held.part(window), window, &graph)
                }.completion()
            }
        }
        func draw(_ window: PictureWindows.Window) async throws(RenderingError) -> GPUSubmission {
            try await drawing("Effects.Window") { graph throws(RenderingError) in
                let light = try picture.map { picture throws(RenderingError) in try graph.cut(picture.texture, to: window.drawn) }
                let target = try graph.effectTexture(like: output, size: window.size, label: "Effects.Window", usage: [.shaderRead, .shaderWrite, .renderTarget])
                try graph.encode(effect, EffectTextures(source: light, destination: target, session: self), in: held.part(window))
                try graph.encode(.copy(from: target, region: window.shown, to: output, at: window.place))
            }
        }

        func parts() async throws(RenderingError) -> GPUSubmission {
            let places = windows.windows()
            try await take()
            try await effect.swept(in: held).async.forEach { each async throws(RenderingError) in try await sweep(each) }
            try await places.dropLast().async.forEach { window async throws(RenderingError) in _ = try await draw(window).completion() }
            return try await draw(places[places.count - 1])
        }
        return try await windows.isWhole
            ? drawing("Effects.Export") { graph throws(RenderingError) in
                try graph.encode(effect, EffectTextures(source: picture?.texture, destination: output, session: self), in: whole)
            } : parts()
    }
}
