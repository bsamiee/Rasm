public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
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
        let (queue, output) = (frame.queue, frame.texture)
        let source: (any MTLTexture)? =
            switch picture {
            case let picture?: try await queue.picture(picture, width: output.width, height: output.height, fit: fit).texture
            case nil: nil
            }
        let shown = context.with { context in
            (context.time, context.loop) = (frame.time / .seconds(1), frame.timeline.loops ? frame.timeline.span / .seconds(1) : context.loop)
            (context.destination, context.headroom) = (frame.colorSpace, queue.colorContract.dynamicRange.effectiveHeadroom)
        }
        return try await render(EffectFrame(covering: output, showing: size, context: shown, budget: budget)) { [self] step async throws(RenderingError) in
            try await queue.ring.submit(label: "Effects.Export", pace: frame.pace) { graph throws(RenderingError) in
                try graph.encode(effect, EffectTextures(source: source, destination: output, session: self), in: step)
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
}
