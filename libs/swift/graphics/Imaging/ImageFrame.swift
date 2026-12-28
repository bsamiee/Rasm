internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
public import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol PictureSequence: Sendable { func picture(at time: Duration, eye: ImageFrame.Eye?) async throws(RenderingError) -> ImageTexture }

extension ImageTexture: PictureSequence { public func picture(at _: Duration, eye _: ImageFrame.Eye?) -> Self { self } }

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

    @discardableResult public func draw(
        bundle: ShaderBundle? = nil, @ListBuilder<Pass> _ passes: (Frame) throws(RenderingError) -> [Pass]
    ) async throws(RenderingError) -> GPUSubmission? {
        let renderer = try Renderer.shared(for: queue.device)
        let program = try passes(renderer.frame(for: texture, at: time / .seconds(1), on: queue.ring))
        return try await renderer.submit(program, on: queue.ring, bundle: bundle, label: "Imaging.Frame", pace: pace)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImagingQueue {
    // --- [PICTURES]

    public func picture(of image: CIImage, width: Int, height: Int, fit: shading_picture_fit = .covering) async throws(RenderingError) -> ImageTexture {
        let texture = try makeTexture(width: width, height: height)
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        try await render(image.placed(in: area, fit: fit), to: texture, bounds: area)
        return try picture(rendered: texture)
    }

    public func picture(_ picture: ImageTexture, width: Int, height: Int, fit: shading_picture_fit = .covering) async throws(RenderingError) -> ImageTexture {
        let texture = picture.texture
        let drawn = try self.picture(rendered: texture)
        let isStored = texture.device === device && texture.width == width && texture.height == height && picture.alpha == .premultiplied
        let isAlike = picture.orientation == drawn.orientation && picture.colorSpace?.name == drawn.colorSpace?.name
        return isStored && isAlike ? picture : try await self.picture(of: picture.image(), width: width, height: height, fit: fit)
    }

    // --- [STILLS]

    public func image(
        at time: Duration = .zero, width: Int, height: Int, role: ColorRole = .drawable, highlights: HighlightMapping? = nil, within memory: PixelBudget = .memory,
        pace: scheduling_pace = scheduling_pace_frame, draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?
    ) async throws(RenderingError) -> CGImage {
        try memory.admit(width: width, height: height, bytesPerPixel: MemoryLayout<SIMD4<Float16>>.stride)
        let texture = try makeTexture(width: width, height: height)
        _ = try await draw(ImageFrame(queue: self, timeline: .still(at: time), index: 0, eye: nil, texture: texture, pace: pace))?.completion()
        return try await createCGImage(from: picture(rendered: texture).image(), role: role, highlights: highlights, within: memory)
    }

    @discardableResult public func export(
        to url: URL, as encoding: ImageEncoding, over timeline: ImageTimeline = .still(), width: Int, height: Int, layout: BitmapLayout? = nil, within memory: PixelBudget = .memory,
        pace: scheduling_pace = scheduling_pace_shared, progress: (@Sendable (Double) async -> Void)? = nil, draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?
    ) async throws(RenderingError) -> [URL] {
        try timeline.requireFrames()
        let layout = layout ?? (colorContract.dynamicRange.isExtended ? .rgba16Float : .rgba8)
        let stored: PixelColorSpace = colorContract.prefersDisplayP3 ? .displayP3 : .sRGB
        let names = url.numbered(timeline.count)
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await write(timeline, width: width, height: height, within: memory, pace: pace, progress: progress, draw: draw) { [self] frames async throws(RenderingError) in
                try await RasterRevision(picture(rendered: frames[0].texture)).export(
                    to: staging.appending(component: names[frames[0].index]), as: encoding, layout: layout, colorSpace: layout.isFloating ? nil : stored.cgColorSpace, context: ciContext)
            }
            return names
        }
    }

    func write(
        _ timeline: ImageTimeline, width: Int, height: Int, eyes: [ImageFrame.Eye?] = [nil], within memory: PixelBudget, pace: scheduling_pace, progress: (@Sendable (Double) async -> Void)?,
        draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?, keep: @escaping @Sendable ([ImageFrame]) async throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        let bytes = MemoryLayout<SIMD4<Float16>>.stride * eyes.count
        try memory.admit(width: width, height: height, bytesPerPixel: bytes)
        let depth = min(timeline.count, ring.depth.rawValue, memory.bytes / (width * height * bytes))
        let textures = try (0..<depth).map { _ throws(RenderingError) in try eyes.map { _ throws(RenderingError) in try makeTexture(width: width, height: height) } }
        let (free, lend) = AsyncStream<Int>.makeStream()
        let (drawn, hand) = AsyncStream<(frames: [ImageFrame], submissions: [GPUSubmission])>.makeStream()
        textures.indices.forEach { index in lend.yield(index) }
        async let kept = Result { () async throws(RenderingError) in
            defer { lend.finish() }
            try await drawn.forEach { frames, submissions async throws(RenderingError) in
                try await submissions.async.forEach { submission async throws(RenderingError) in _ = try await submission.completion() }
                try await keep(frames)
                lend.yield(frames[0].index + depth)
                await progress?(Double(frames[0].index + 1) / Double(timeline.count))
            }
        }
        try await free.prefix(timeline.count).forEach { index async throws(RenderingError) in
            try RenderingError.checkCancellation()
            let frames = zip(eyes, textures[index % depth]).map { eye, texture in ImageFrame(queue: self, timeline: timeline, index: index, eye: eye, texture: texture, pace: pace) }
            var submissions: [GPUSubmission] = []
            try await frames.async.forEach { frame async throws(RenderingError) in
                let submission = try await draw(frame)
                submissions.append(contentsOf: [submission].compacted())
            }
            hand.yield((frames, submissions))
        }
        hand.finish()
        try await kept.get()
        try RenderingError.checkCancellation()
    }
}

extension URL {
    fileprivate func numbered(_ count: Int) -> [String] {
        let (stem, type, digits) = (deletingPathExtension().lastPathComponent, pathExtension, max(4, String(count).count))
        let numbers = (1...count).map { number in "\(number)" }.map { number in String(repeating: "0", count: digits - number.count) + number }
        return count == 1 ? [lastPathComponent] : numbers.map { number in "\(stem)-\(number).\(type)" }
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
        let turn = CGAffineTransform(translationX: -extent.midX, y: -extent.midY).concatenating(CGAffineTransform(scaleX: side.x, y: side.y))
            .concatenating(CGAffineTransform(translationX: area.midX, y: area.midY))
        let laid = clampedToExtent().transformed(by: turn, highQualityDownsample: side.min() < 1).cropped(to: extent.applying(turn))
        return laid.composited(over: CIImage(color: .clear)).cropped(to: area)
    }
}
