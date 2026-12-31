internal import Concurrency
internal import Containers
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import Encoding
public import Foundation
public import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ComputeEffectSession {
    @discardableResult public func draw(
        _ effect: some ComputeEffect, over source: (any PictureSequence)? = nil, into frame: ImageFrame, showing size: CGSize? = nil, fit: shading_picture_fit = .covering,
        in context: EffectContext = .idle, budget: EffectBudget = .export
    ) async throws(RenderingError) -> GPUSubmission? {
        let (queue, output) = (frame.queue, frame.texture)
        let shown = context.with { context in
            (context.time, context.loop) = (frame.time / .seconds(1), frame.timeline.loops ? frame.timeline.span / .seconds(1) : context.loop)
            (context.eye, context.destination, context.headroom) = (frame.eye, frame.colorSpace, queue.colorContract.dynamicRange.effectiveHeadroom)
        }
        let session = frame.eye.map { eye in rooted(at: eye) } ?? self
        let revision = queue.ring.historyRevision
        var prior: GPUSubmission?
        return try await session.render(EffectFrame(covering: output, showing: size, context: shown, budget: budget)) { step async throws(RenderingError) in
            _ = try await prior?.completion()
            let picture: ImageTexture? =
                switch try await source?.picture(at: .seconds(effect.sourceTime(at: step.context.time)), eye: frame.eye) {
                case let picture?: try await queue.picture(picture, width: output.width, height: output.height, fit: fit)
                case nil: nil
                }
            try RenderingError.checkCancellation()
            try RenderingError.require(queue.ring.historyRevision == revision, .cancelled)
            let ticket = try await session.submit(effect, over: picture, into: frame, in: step)
            prior = ticket
            return ticket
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
