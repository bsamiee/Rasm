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

    @discardableResult public func draw(_ image: CIImage, fit: picture_fit = .covering) async throws(RenderingError) -> GPUSubmission? {
        let area = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        try await queue.render(image.placed(in: area, fit: fit), to: texture, bounds: area)
        return nil
    }

    @discardableResult public func draw(_ picture: ImageTexture, fit: picture_fit = .covering) async throws(RenderingError) -> GPUSubmission? { try await draw(picture.image(), fit: fit) }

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

    public func picture(of image: CIImage, width: Int, height: Int, fit: picture_fit = .covering) async throws(RenderingError) -> ImageTexture {
        let texture = try makeTexture(width: width, height: height)
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        try await render(image.placed(in: area, fit: fit), to: texture, bounds: area)
        return try picture(rendered: texture)
    }

    public func picture(_ picture: ImageTexture, width: Int, height: Int, fit: picture_fit = .covering) async throws(RenderingError) -> ImageTexture {
        let texture = picture.texture
        let drawn = try self.picture(rendered: texture)
        let isDrawnHere = texture.device === device && picture.orientation == drawn.orientation && picture.alpha == .premultiplied && picture.colorSpace?.name == drawn.colorSpace?.name
        return texture.width == width && texture.height == height && isDrawnHere ? picture : try await self.picture(of: picture.image(), width: width, height: height, fit: fit)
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
        to url: URL, as encoding: ImageEncoding, over timeline: ImageTimeline = .still(), width: Int, height: Int, layout: StreamingPixelLayout? = nil, within memory: PixelBudget = .memory,
        pace: scheduling_pace = scheduling_pace_shared, progress: (@Sendable (Double) async -> Void)? = nil, draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?
    ) async throws(RenderingError) -> [URL] {
        try timeline.requireFrames()
        try memory.admit(width: width, height: height, bytesPerPixel: MemoryLayout<SIMD4<Float16>>.stride)
        let layout = layout ?? (colorContract.dynamicRange.isExtended ? .rgba16Float : .rgba8)
        let stored: PixelColorSpace = colorContract.prefersDisplayP3 ? .displayP3 : .sRGB
        let texture = try makeTexture(width: width, height: height)
        let names = url.numbered(timeline.count)
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await names.enumerated().async.forEach { index, name async throws(RenderingError) in
                try RenderingError.checkCancellation()
                _ = try await draw(ImageFrame(queue: self, timeline: timeline, index: index, eye: nil, texture: texture, pace: pace))?.completion()
                try await RasterRevision(picture(rendered: texture).image()).export(
                    to: staging.appending(component: name), as: encoding, layout: layout, colorSpace: layout.isFloating ? nil : stored.cgColorSpace, context: ciContext,
                    maximumStripBytes: max(4_194_304, width * layout.bytesPerPixel))
                await progress?(Double(index + 1) / Double(names.count))
            }
            return names
        }
    }
}

extension ImageTimeline {
    func requireFrames() throws(RenderingError) {
        switch count {
        case 1...: ()
        default: throw .refused(RenderingError.Refusal(.invalid, at: "timeline", stating: "The timeline holds no frame. Its span and its frames per second have to be above 0"))
        }
    }
}

extension URL {
    fileprivate func numbered(_ count: Int) -> [String] {
        let digits = max(4, String(count).count)
        let (stem, type) = (deletingPathExtension().lastPathComponent, pathExtension)
        return count == 1
            ? [lastPathComponent]
            : (1...count).map { number in
                let text = String(number)
                return "\(stem)-\(String(repeating: "0", count: digits - text.count))\(text).\(type)"
            }
    }
}

extension CIImage {
    fileprivate func placed(in area: CGRect, fit: picture_fit) -> CIImage {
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
