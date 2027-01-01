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

    // --- [OUTPUT]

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
        maximumStripBytes: Int? = nil, pace: scheduling_pace = scheduling_pace.shared, progress: (@Sendable (Double) async -> Void)? = nil,
        draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?
    ) async throws(RenderingError) -> [URL] {
        try timeline.requireFrames()
        let deep = colorContract.dynamicRange.isExtended || encoding.range.traits.requiresFloat
        let layout = layout ?? BitmapLayout(deep ? .half : .byte, isGray: encoding.hdrBase?.model == .monochrome)
        let stored: PixelColorSpace = colorContract.prefersDisplayP3 ? .displayP3 : .sRGB
        let space = layout.isFloating || layout.isGray ? nil : stored.cgColorSpace
        let names = url.numbered(timeline.count)
        let fitted = try CGSize(width: width, height: height).fittedPixels(longestSide: encoding.longestSide ?? .max)
        let type = try encoding.type(of: url)
        let base = try encoding.rendered(into: type, extended: layout.isFloating, opaque: layout.isOpaque).standard
        let strip = try memory.strip(width: fitted.width, height: fitted.height, layout: layout, base: base, maximum: maximumStripBytes)
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            let disk = try PixelBudget(ofVolumeHolding: staging)
            try await write(timeline, width: width, height: height, converting: strip.row, within: memory, pace: pace, progress: progress, draw: draw) {
                [self] frames, remaining async throws(RenderingError) in
                try await RasterRevision(picture(rendered: frames[0].texture)).write(
                    to: staging.appending(component: names[frames[0].index]), as: type, encoding: encoding, layout: layout, colorSpace: space, context: ciContext, maximumStripBytes: strip.bytes,
                    disk: disk, memory: memory, available: remaining)
            }
            return names
        }
    }

    func write(
        _ timeline: ImageTimeline, width: Int, height: Int, eyes: [ImageFrame.Eye?] = [nil], converting group: Int, within memory: PixelBudget, pace: scheduling_pace,
        progress: (@Sendable (Double) async -> Void)?, ending: Deferred<Void, RenderingError> = Deferred(), draw: (ImageFrame) async throws(RenderingError) -> GPUSubmission?,
        keep: @escaping @Sendable ([ImageFrame], Int) async throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        let slot = try memory.admit(width: width, height: height, bytesPerPixel: colorContract.workingLayout.bytesPerPixel * eyes.count)
        try RenderingError.require(group <= memory.bytes - slot, .capacity(Int(clamping: Int128(slot) + Int128(group)), limit: memory.bytes))
        func allocate() throws(RenderingError) -> [any MTLTexture] { try eyes.map { _ throws(RenderingError) in try makeTexture(width: width, height: height) } }
        let first = try allocate()
        let bytes = max(slot, Int(clamping: first.reduce(Int128.zero) { total, texture in total + Int128(texture.allocatedSize) }))
        let depth = min(timeline.count, ring.depth.rawValue, (memory.bytes - group) / bytes)
        try RenderingError.require(depth > 0, .capacity(Int(clamping: Int128(bytes) + Int128(group)), limit: memory.bytes))
        let textures = try [first] + (1..<depth).map { _ throws(RenderingError) in try allocate() }
        let remaining = memory.bytes - depth * bytes
        let (free, lend) = AsyncStream<Void>.makeStream()
        let (drawn, hand) = AsyncStream<(frames: [ImageFrame], submissions: [GPUSubmission?])>.makeStream()
        textures.indices.forEach { _ in lend.yield() }
        async let kept: Void = ending.failing { () async throws(RenderingError) in
            defer { lend.finish() }
            var groups = drawn.makeAsyncIterator()
            try await (0..<timeline.count).async.forEach { index async throws(RenderingError) in
                let (frames, submissions) = try RenderingError.require(await groups.next(isolation: #isolation), or: .cancelled)
                try await submissions.async.forEach { submission async throws(RenderingError) in _ = try await submission?.completion() }
                try ending.requireWriting()
                try await keep(frames, remaining)
                try ending.requireWriting()
                lend.yield()
                await progress?(Double(index + 1) / Double(timeline.count))
            }
        }
        do {
            defer { hand.finish() }
            await ending.failing { () async throws(RenderingError) in
                var slots = free.makeAsyncIterator()
                try await (0..<timeline.count).async.forEach { index async throws(RenderingError) in
                    try RenderingError.require(await slots.next(isolation: #isolation) != nil, .cancelled)
                    let frames = zip(eyes, textures[index % depth]).map { eye, texture in ImageFrame(queue: self, timeline: timeline, index: index, eye: eye, texture: texture, pace: pace) }
                    var submissions: [GPUSubmission?] = []
                    try await frames.async.forEach { frame async throws(RenderingError) in
                        try ending.requireWriting()
                        submissions.append(try await draw(frame))
                    }
                    try ending.requireWriting()
                    switch hand.yield((frames, submissions)) {
                    case .enqueued: ()
                    default: throw .cancelled
                    }
                }
            }
        }
        await kept
        try ending.requireWriting()
    }
}

extension CIImage {
    func placed(in area: CGRect, fit: shading_picture_fit) -> CIImage {
        switch extent {
        case area: return self
        case .infinite: return cropped(to: area)
        case let bounds where bounds.isEmpty: return CIImage(color: .clear).cropped(to: area)
        case let bounds:
            let scale = SIMD2(area.width / bounds.width, area.height / bounds.height)
            let side =
                switch fit {
                case .stretched: scale
                case .contained: SIMD2(repeating: scale.min())
                case .covering: SIMD2(repeating: scale.max())
                }
            let turn = CGAffineTransform(a: side.x, b: 0, c: 0, d: side.y, tx: area.midX - bounds.midX * side.x, ty: area.midY - bounds.midY * side.y)
            let laid = clampedToExtent().transformed(by: turn, highQualityDownsample: side.min() < 1).cropped(to: bounds.applying(turn))
            return laid.composited(over: CIImage(color: .clear)).cropped(to: area)
        }
    }
}

extension Deferred where Success == Void, Failure == RenderingError {
    func requireWriting() throws(RenderingError) {
        try result?.get()
        try RenderingError.checkCancellation()
    }

    fileprivate func failing(_ work: () async throws(RenderingError) -> Void) async { do throws(RenderingError) { try await work() } catch { resolve(with: .failure(error)) } }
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
