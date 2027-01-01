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

extension Duration {
    static func frame(at seconds: Double) throws(RenderingError) -> Self {
        try RenderingError.require(Int64(exactly: seconds.rounded(.towardZero)) != nil, .parameters)
        return .seconds(seconds)
    }
}

extension ComputeEffectSession {
    @discardableResult public func draw(
        _ effect: some ComputeEffect, over source: (any PictureSequence)? = nil, into frame: ImageFrame, showing size: CGSize? = nil, fit: shading_picture_fit = .covering,
        in context: EffectContext = .idle, budget: EffectBudget = .export
    ) async throws(RenderingError) -> GPUSubmission? {
        let (queue, output, time) = (frame.queue, frame.texture, frame.time)
        let revision = queue.ring.historyRevision
        func requireCurrent() throws(RenderingError) { try RenderingError.require(!Task.isCancelled && queue.ring.historyRevision == revision, .cancelled) }
        try requireCurrent()
        try require(queue.ring, at: revision)
        let shown = context.with { context in
            (context.time, context.loop) = (time / .seconds(1), frame.timeline.loops ? frame.timeline.span / .seconds(1) : context.loop)
            (context.eye, context.destination, context.headroom) = (frame.eye, frame.colorSpace, queue.colorContract.dynamicRange.effectiveHeadroom)
        }
        let session = frame.eye.map { eye in rooted(at: eye) } ?? self
        var prior: GPUSubmission?
        return try await session.render(EffectFrame(covering: output, showing: size, context: shown, budget: budget)) { step async throws(RenderingError) in
            do throws(RenderingError) { _ = try await prior?.completion() } catch where error == .cancelled {
                _ = try await withTaskCancellationShield { () async throws(RenderingError) in try await prior?.completion() }
                throw error
            }
            try requireCurrent()
            let picture: ImageTexture?
            switch source {
            case let source?:
                let sample = effect.sourceTime(at: step.context.time)
                let image = try await source.picture(at: sample == shown.time ? time : .frame(at: sample), eye: frame.eye)
                try requireCurrent()
                picture = try await queue.picture(image, width: output.width, height: output.height, fit: fit)
            case nil: picture = nil
            }
            try requireCurrent()
            let ticket = try await session.submit(effect, over: picture, into: frame, in: step, at: revision)
            prior = ticket
            return ticket
        }
    }
}

extension Renderer {
    public func image(
        from picture: CGImage, through effect: some ComputeEffect, showing size: CGSize? = nil, in context: EffectContext = .idle, color: PixelContract = .edr, within memory: PixelBudget = .memory,
        budget: EffectBudget = .export
    ) async throws(RenderingError) -> CGImage {
        let queue = try imageContext(color: color)
        let session = ComputeEffectSession(ring: queue.ring)
        return try await queue.image(at: .frame(at: context.time), width: picture.width, height: picture.height, within: memory) { frame async throws(RenderingError) in
            let source = try await queue.picture(of: CIImage(cgImage: picture), width: picture.width, height: picture.height)
            return try await session.draw(effect, over: source, into: frame, showing: size, in: context, budget: budget)
        }
    }

    public func export(
        _ edit: ClipEdit, through effect: some ComputeEffect, to url: URL, as encoding: ClipEncoding? = nil, over timeline: ImageTimeline? = nil, width: Int? = nil, height: Int? = nil,
        showing size: CGSize? = nil, in context: EffectContext = .idle, color: PixelContract? = nil, sounds: [ClipSound] = [], within memory: PixelBudget = .memory, budget: EffectBudget = .export,
        progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) {
        let headroom = edit.headroom
        let pixels = color ?? PixelContract(drawablePixelFormat: .rgba16Float, colorSpace: context.destination.linear, dynamicRange: headroom > 1 ? .edr(headroom: headroom) : .sdr)
        let queue = try imageContext(color: pixels)
        let session = ComputeEffectSession(ring: queue.ring)
        try await queue.export(edit, to: url, as: encoding, over: timeline, width: width, height: height, sounds: sounds, within: memory, progress: progress) { frame async throws(RenderingError) in
            try await session.draw(effect, over: edit, into: frame, showing: size, in: context, budget: budget)
        }
    }
}
