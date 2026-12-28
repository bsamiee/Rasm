public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Foundation
public import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ComputeEffectSession {
    @discardableResult public func draw(
        _ effect: some ComputeEffect, over picture: ImageTexture? = nil, into frame: ImageFrame, showing size: CGSize? = nil, fit: picture_fit = .covering, in context: EffectContext = .idle,
        budget: EffectBudget = .export
    ) async throws(RenderingError) -> GPUSubmission? {
        let source: ImageTexture? =
            switch picture {
            case let picture?: try await frame.queue.picture(picture, width: frame.texture.width, height: frame.texture.height, fit: fit)
            case nil: nil
            }
        return try await drawn(effect, into: frame, showing: size, in: context, budget: budget) { _ in source }
    }

    @discardableResult public func draw(
        _ effect: some ComputeEffect, over edit: ClipEdit, into frame: ImageFrame, showing size: CGSize? = nil, fit: picture_fit = .covering, in context: EffectContext = .idle,
        budget: EffectBudget = .export
    ) async throws(RenderingError) -> GPUSubmission? {
        try await drawn(effect, into: frame, showing: size, in: context, budget: budget) { time async throws(RenderingError) in
            try await frame.queue.picture(edit.picture(at: .seconds(effect.sourceTime(at: time)), eye: frame.eye), width: frame.texture.width, height: frame.texture.height, fit: fit)
        }
    }

    private func drawn(
        _ effect: some ComputeEffect, into frame: ImageFrame, showing size: CGSize?, in context: EffectContext, budget: EffectBudget,
        over source: (Double) async throws(RenderingError) -> ImageTexture?
    ) async throws(RenderingError) -> GPUSubmission? {
        let (queue, output) = (frame.queue, frame.texture)
        let shown = context.with { context in
            (context.time, context.loop) = (frame.time / .seconds(1), frame.timeline.loops ? frame.timeline.span / .seconds(1) : context.loop)
            (context.destination, context.headroom) = (frame.colorSpace, queue.colorContract.dynamicRange.effectiveHeadroom)
        }
        let session = frame.eye.map { eye in instance(eye) } ?? self
        return try await session.render(EffectFrame(covering: output, showing: size, context: shown, budget: budget)) { step async throws(RenderingError) in
            let picture = try await source(step.context.time)
            return try await queue.ring.submit(label: "Effects.Export", pace: frame.pace) { graph throws(RenderingError) in
                try graph.encode(effect, EffectTextures(source: picture?.texture, destination: output, session: session), in: step)
            }
        }
    }
}

extension Renderer {
    public func image(
        from picture: CGImage, through effect: some ComputeEffect, showing size: CGSize? = nil, in context: EffectContext = .idle, color: PixelContract = .edr
    ) async throws(RenderingError) -> CGImage {
        let queue = try imageContext(color: color)
        let session = ComputeEffectSession(ring: queue.ring)
        return try await queue.image(at: .seconds(context.time), width: picture.width, height: picture.height) { frame async throws(RenderingError) in
            let source = try await queue.picture(of: CIImage(cgImage: picture), width: picture.width, height: picture.height)
            return try await session.draw(effect, over: source, into: frame, showing: size, in: context)
        }
    }

    public func export(
        _ edit: ClipEdit, through effect: some ComputeEffect, to url: URL, as encoding: ClipEncoding? = nil, over timeline: ImageTimeline? = nil, width: Int? = nil, height: Int? = nil,
        showing size: CGSize? = nil, in context: EffectContext = .idle, sounds: [ClipSound] = [], progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) {
        let queue = try imageContext(color: PixelContract(dynamicRange: edit.headroom > 1 ? .edr(headroom: edit.headroom) : .sdr))
        let session = ComputeEffectSession(ring: queue.ring)
        try await queue.export(edit, to: url, as: encoding, over: timeline, width: width, height: height, sounds: sounds, progress: progress) { frame async throws(RenderingError) in
            try await session.draw(effect, over: edit, into: frame, showing: size, in: context)
        }
    }
}
