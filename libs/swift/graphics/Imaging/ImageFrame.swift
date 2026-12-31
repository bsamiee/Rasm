internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol PictureSequence: Sendable { func picture(at time: Duration, eye: ImageFrame.Eye?) async throws(RenderingError) -> ImageTexture }

public struct ImageFrame: Sendable {
    public enum Eye: Int, CaseIterable, Sendable {
        case left
        case right
    }

    public let queue: ImagingQueue
    public let timeline: ImageTimeline
    public let index: Int
    public let eye: Eye?
    public let texture: any MTLTexture
    public let pace: scheduling_pace

    public var time: Duration { timeline.time(of: index) }

    public var colorSpace: PixelColorSpace { queue.colorContract.pixelColorSpace(for: .working) ?? .extendedLinearDisplayP3 }

    // --- [DRAWING]

    @discardableResult public func draw(_ image: CIImage, fit: shading_picture_fit = .covering) async throws(RenderingError) -> GPUSubmission? {
        let area = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        try await queue.render(image.placed(in: area, fit: fit), to: texture, bounds: area)
        return nil
    }

    @discardableResult public func draw(_ picture: ImageTexture, fit: shading_picture_fit = .covering) async throws(RenderingError) -> GPUSubmission? { try await draw(picture.image(), fit: fit) }

    @discardableResult public func draw(bundle: ShaderBundle? = nil, @ListBuilder<Pass> _ passes: (Frame) throws(RenderingError) -> [Pass]) async throws(RenderingError) -> GPUSubmission? {
        let (renderer, ring) = (try queue.renderer, queue.ring)
        let revision = ring.historyRevision
        let program = try passes(renderer.frame(for: texture, at: time / .seconds(1), on: ring))
        return try await renderer.submit(program, on: ring, bundle: bundle, label: "Imaging.Frame", pace: pace) { () throws(RenderingError) in
            try RenderingError.checkCancellation()
            try RenderingError.require(ring.historyRevision == revision, .cancelled)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageTexture: PictureSequence { public func picture(at _: Duration, eye _: ImageFrame.Eye?) -> Self { self } }

extension ImagingQueue {
    // --- [PICTURES]

    public func picture(of image: CIImage, width: Int, height: Int, fit: shading_picture_fit = .covering) async throws(RenderingError) -> ImageTexture {
        let texture = try makeTexture(width: width, height: height)
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        try await render(image.placed(in: area, fit: fit), to: texture, bounds: area)
        return try picture(rendered: texture)
    }

    public func picture(_ picture: ImageTexture, width: Int, height: Int, fit: shading_picture_fit = .covering) async throws(RenderingError) -> ImageTexture {
        let picture = try local(picture)
        let (texture, drawn) = (picture.texture, try self.picture(rendered: picture.texture))
        let isStored = texture.width == width && texture.height == height && picture.alpha == drawn.alpha
        let isAlike = picture.orientation == drawn.orientation && picture.colorSpace == drawn.colorSpace
        return isStored && isAlike ? picture : try await self.picture(of: picture.image(), width: width, height: height, fit: fit)
    }

    private func local(_ picture: ImageTexture) throws(RenderingError) -> ImageTexture {
        switch picture.texture {
        case let texture where texture.device === device: return picture
        case let texture:
            let surface = try RenderingError.require(texture.iosurface, or: .unmet(.sameDevice))
            let view = try makeTexture(from: surface, pixelFormat: texture.pixelFormat, planeIndex: texture.iosurfacePlane, usage: .shaderRead)
            return ImageTexture(view, colorSpace: picture.colorSpace, orientation: picture.orientation, alpha: picture.alpha)
        }
    }

    // --- [STILLS]

    public func image(
        at time: Duration = .zero, width: Int, height: Int, role: ColorRole = .drawable, highlights: HighlightMapping? = nil, within memory: PixelBudget = .memory,
        pace: scheduling_pace = scheduling_pace.frame, draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?
    ) async throws(RenderingError) -> CGImage {
        try memory.admit(width: width, height: height, bytesPerPixel: colorContract.workingLayout.bytesPerPixel)
        let texture = try makeTexture(width: width, height: height)
        _ = try await draw(ImageFrame(queue: self, timeline: .still(at: time), index: 0, eye: nil, texture: texture, pace: pace))?.completion()
        return try await createCGImage(from: picture(rendered: texture).image(), role: role, highlights: highlights, within: memory)
    }

    @discardableResult public func export(
        to url: URL, as encoding: ImageEncoding, over timeline: ImageTimeline = .still(), width: Int, height: Int, layout: BitmapLayout? = nil, within memory: PixelBudget = .memory,
        pace: scheduling_pace = scheduling_pace.shared, progress: (@Sendable (Double) async -> Void)? = nil, draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?
    ) async throws(RenderingError) -> [URL] {
        try timeline.requireFrames()
        let layout = layout ?? (colorContract.dynamicRange.isExtended ? .rgba16Float : .rgba8)
        let stored: PixelColorSpace = colorContract.prefersDisplayP3 ? .displayP3 : .sRGB
        let names = url.numbered(timeline.count)
        let row = try memory.admit(width: width, height: 1, bytesPerPixel: layout.bytesPerPixel)
        let strip = row * min(height, max(1, 4_194_304 / row))
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await write(timeline, width: width, height: height, converting: strip, within: memory, pace: pace, progress: progress, draw: draw) { [self] frames async throws(RenderingError) in
                let grant = try await memory.reserve(strip)
                try await RasterRevision(picture(rendered: frames[0].texture)).export(
                    to: staging.appending(component: names[frames[0].index]), as: encoding, layout: layout, colorSpace: layout.isFloating ? nil : stored.cgColorSpace, context: ciContext, atMost: strip,
                    holding: grant)
            }
            return names
        }
    }

    func write(
        _ timeline: ImageTimeline, width: Int, height: Int, eyes: [ImageFrame.Eye?] = [nil], converting group: Int, within memory: PixelBudget, pace: scheduling_pace,
        progress: (@Sendable (Double) async -> Void)?, draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?, keep: @escaping @Sendable ([ImageFrame]) async throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        let slot = try memory.admit(width: width, height: height, bytesPerPixel: colorContract.workingLayout.bytesPerPixel * eyes.count)
        let depth = min(timeline.count, ring.depth.rawValue, (memory.bytes - group) / slot)
        try RenderingError.require(depth > 0, .capacity(slot + group, limit: memory.bytes))
        let textures = try (0..<depth).map { _ throws(RenderingError) in try eyes.map { _ throws(RenderingError) in try makeTexture(width: width, height: height) } }
        let (free, lend) = AsyncStream<Int>.makeStream()
        let (drawn, hand) = AsyncStream<(frames: [ImageFrame], submissions: [GPUSubmission?])>.makeStream()
        let ending = Deferred<Void, RenderingError>()
        textures.indices.forEach { index in lend.yield(index) }
        async let kept: Void = Self.keep(drawn, returning: lend, over: timeline.count, depth: depth, ending: ending, progress: progress, keep)
        await ending.failing { () async throws(RenderingError) in
            defer { hand.finish() }
            try await free.prefix(timeline.count).forEach { index async throws(RenderingError) in
                let frames = zip(eyes, textures[index % depth]).map { eye, texture in ImageFrame(queue: self, timeline: timeline, index: index, eye: eye, texture: texture, pace: pace) }
                var submissions: [GPUSubmission?] = []
                try await frames.async.forEach { frame async throws(RenderingError) in
                    try ending.result?.get()
                    try RenderingError.checkCancellation()
                    submissions.append(try await draw(frame))
                }
                hand.yield((frames, submissions))
            }
        }
        await kept
        try ending.result?.get()
        try RenderingError.checkCancellation()
    }

    private static func keep(
        _ drawn: AsyncStream<(frames: [ImageFrame], submissions: [GPUSubmission?])>, returning lend: AsyncStream<Int>.Continuation, over count: Int, depth: Int, ending: Deferred<Void, RenderingError>,
        progress: (@Sendable (Double) async -> Void)?, _ keep: @Sendable ([ImageFrame]) async throws(RenderingError) -> Void
    ) async {
        defer { lend.finish() }
        await ending.failing { () async throws(RenderingError) in
            try await drawn.forEach { frames, submissions async throws(RenderingError) in
                try await submissions.async.forEach { submission async throws(RenderingError) in _ = try await submission?.completion() }
                try ending.result?.get()
                try RenderingError.checkCancellation()
                try await keep(frames)
                lend.yield(frames[0].index + depth)
                await progress?(Double(frames[0].index + 1) / Double(count))
            }
        }
    }
}

extension Deferred where Success == Void {
    fileprivate func failing(_ work: () async throws(Failure) -> Void) async { do throws(Failure) { try await work() } catch { resolve(with: .failure(error)) } }
}

extension URL {
    fileprivate func numbered(_ count: Int) -> [String] {
        let (stem, type, digits) = (deletingPathExtension().lastPathComponent, pathExtension, max(4, String(count).count))
        return count == 1
            ? [lastPathComponent]
            : (1...count).map { index in
                let number = String(index)
                return "\(stem)-\(String(repeating: "0", count: digits - number.count))\(number).\(type)"
            }
    }
}

extension CIImage {
    func placed(in area: CGRect, fit: shading_picture_fit) -> CIImage {
        let scale = SIMD2(area.width / extent.width, area.height / extent.height)
        let side =
            switch fit {
            case .stretched: scale
            case .contained: SIMD2(repeating: scale.min())
            case .covering: SIMD2(repeating: scale.max())
            }
        let turn = CGAffineTransform(a: side.x, b: 0, c: 0, d: side.y, tx: area.midX - extent.midX * side.x, ty: area.midY - extent.midY * side.y)
        let laid = clampedToExtent().transformed(by: turn, highQualityDownsample: side.min() < 1).cropped(to: extent.applying(turn))
        return laid.composited(over: CIImage(color: .clear)).cropped(to: area)
    }
}
