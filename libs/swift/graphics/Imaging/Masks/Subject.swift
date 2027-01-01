internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
public import CoreVideo
internal import Encoding
public import Foundation
public import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public enum PictureSubject: Sendable {
    case foreground
    case people
}

public struct IterativeSegmentation: ~Copyable, Sendable {
    public enum Seed: Sendable {
        case point(CGPoint)
        case box(CGRect)
        case scribble(CVReadOnlyPixelBuffer)
    }

    public enum Refinement: Sendable {
        case include
        case exclude
    }

    private let request: GenerateIterativeSegmentationRequest
    private let input: SegmentationImage

    public init?(
        of picture: RasterRevision, from topLeftSeed: Seed, revision: GenerateIterativeSegmentationRequest.Revision? = nil, longestSide: Int = PictureWindows.side, within memory: PixelBudget = .memory
    ) throws(RenderingError) {
        try RenderingError.checkCancellation()
        let size = picture.bounds.size
        let seed: GenerateIterativeSegmentationRequest? =
            switch topLeftSeed {
            case .point(let place): size.selection(at: place).map { .init(seedPoint: $0, revision) }
            case .box(let box): size.selection(in: box).map { .init(seedBox: $0, revision) }
            case .scribble(let buffer): .init(seedScribbleBuffer: buffer, revision)
            }
        switch seed {
        case let seed?:
            let image = try SegmentationImage(picture, longestSide: longestSide, within: memory)
            (request, input) = (seed, image)
        case nil: return nil
        }
    }

    public var qualityLevel: GenerateIterativeSegmentationRequest.QualityLevel {
        get { request.qualityLevel }
        set { request.qualityLevel = newValue }
    }

    public var assetStatus: DownloadableAssetsRequestStatus { get async { await request.assetStatus } }

    public mutating func downloadAssets(progress: consuming Subprogress? = nil) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        do {
            switch consume progress {
            case let progress?: try await request.downloadAssets(progress: progress)
            case nil: try await request.downloadAssets()
            }
        } catch { throw .segmentation(error) }
        try RenderingError.checkCancellation()
    }

    public mutating func refine(_ refinement: Refinement, at topLeftPlace: CGPoint) throws(RenderingError) {
        try RenderingError.checkCancellation()
        let point = try RenderingError.require(input.bounds.size.selection(at: topLeftPlace), or: .unmet(.region))
        do {
            switch refinement {
            case .include: try request.addIncludedPoint(point)
            case .exclude: try request.addExcludedPoint(point)
            }
        } catch { throw .segmentation(error) }
    }

    @concurrent public mutating func mask() async throws(RenderingError) -> CVReadOnlyPixelBuffer? {
        try RenderingError.checkCancellation()
        let status = await assetStatus
        try RenderingError.checkCancellation()
        switch status {
        case .ready: return try await input.mask { [request] handler in try await handler.perform(request)?.pixelBuffer }
        case .error(let error): throw .segmentation(error)
        case .notReady, .downloading: throw .unmet(.requiredInput)
        @unknown default: throw .unmet(.requiredInput)
        }
    }

    @concurrent public mutating func matte() async throws(RenderingError) -> RasterRevision? { try await mask()?.matte(in: input.bounds) }
}

private struct SegmentationImage: Sendable {
    let bounds: CGRect
    private let handler: ImageRequestHandler
    private let memory: PixelBudget
    private let share: Int

    init(_ picture: RasterRevision, longestSide: Int, within memory: PixelBudget) throws(RenderingError) {
        let (image, width, height) = try picture.image().fitted(longestSide: longestSide)
        share = try memory.admit(width: width, height: height, bytesPerPixel: picture.layout.bytesPerPixel + MemoryLayout<Float>.stride)
        (bounds, handler, self.memory) = (picture.bounds, ImageRequestHandler(image), memory)
    }

    func mask(_ perform: (ImageRequestHandler) async throws(any Error) -> CVReadOnlyPixelBuffer?) async throws(RenderingError) -> CVReadOnlyPixelBuffer? {
        try await memory.holding(share) { () async throws(RenderingError) in
            let result = try await Result { try await perform(handler) }.mapError(RenderingError.segmentation).get()
            try RenderingError.checkCancellation()
            return result
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CVReadOnlyPixelBuffer {
    fileprivate func matte(in bounds: CGRect) throws(RenderingError) -> RasterRevision {
        let gray = CIFilter.colorMatrix()
        gray.inputImage = withUnsafeBuffer { CIImage(cvPixelBuffer: $0, options: [.colorSpace: NSNull()]) }
        let red = CIVector(x: 1, y: 0, z: 0, w: 0)
        (gray.rVector, gray.gVector, gray.bVector) = (red, red, red)
        let image = try RenderingError.require(gray.outputImage, or: .renderFailed(nil)).placed(in: bounds, fit: .stretched)
        return try RasterRevision(image, layout: BitmapLayout(.byte, isGray: true), colorSpace: CGColorSpace(name: CGColorSpace.linearGray))
    }
}

extension RasterRevision {
    @concurrent public func matte(
        of subject: PictureSubject = .foreground, at topLeftPlace: CGPoint? = nil, longestSide: Int = PictureWindows.side, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> RasterRevision? {
        try RenderingError.checkCancellation()
        let point = topLeftPlace.flatMap { place in bounds.size.selection(at: place) }
        let input = try topLeftPlace == nil || point != nil ? SegmentationImage(self, longestSide: longestSide, within: memory) : nil
        let buffer = try await input?.mask { handler in
            let seen =
                switch subject {
                case .foreground: try await handler.perform(GenerateForegroundInstanceMaskRequest())
                case .people: try await handler.perform(GeneratePersonInstanceMaskRequest())
                }
            try RenderingError.checkCancellation()
            return try seen.flatMap { observation in
                let parts = point.map(observation.instanceAtPoint)?.intersection(observation.allInstances) ?? observation.allInstances
                return try parts.isEmpty ? nil : CVReadOnlyPixelBuffer(unsafeBuffer: observation.generateScaledMask(for: parts, scaledToImageFrom: handler))
            }
        }
        return try buffer?.matte(in: bounds)
    }
}

extension CGSize {
    fileprivate func selection(at place: CGPoint) -> NormalizedPoint? { CGRect(origin: .zero, size: self).contains(place) ? NormalizedPoint(imagePoint: place, in: self).verticallyFlipped() : nil }

    fileprivate func selection(in box: CGRect) -> NormalizedRect? {
        let region = box.hasFinitePixels ? box.intersection(CGRect(origin: .zero, size: self)) : .null
        return region.hasFinitePixels ? NormalizedRect(imageRect: region, in: self).verticallyFlipped() : nil
    }
}

extension RenderingError {
    fileprivate static func segmentation(_ error: any Error) -> Self {
        switch error {
        case is CancellationError, VisionError.requestCancelled: .cancelled
        case let failure as Self: failure
        default: Task.isCancelled ? .cancelled : .renderFailed(error as NSError)
        }
    }
}

extension Renderer {
    public func cutout(
        of picture: RasterRevision, by matte: RasterRevision, before scene: RasterRevision? = nil, parting foreground: imaging_foreground = .hair, longestSide: Int = PictureWindows.side / 2,
        within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> RasterRevision {
        try RenderingError.checkCancellation()
        try RenderingError.require(longestSide > 0, .parameters)
        let queue = try imageContext(color: PixelContract(keeping: picture.layout))
        let (_, width, height) = try picture.bounds.finitePixelExtent()
        let size = SIMD2(width, height)
        let working = queue.colorContract.workingLayout.bytesPerPixel
        let output = try memory.admit(width: width, height: height, bytesPerPixel: working)
        let limit = device.maximumTexture2DExtent
        let halvings = PictureWindows.halvings(of: size, fitting: min(longestSide, limit))
        let maskBytes = queue.colorContract.pixelFormat(for: .mask).layout.block.bytes
        let reading = working + maskBytes
        let inputsPerPixel = reading + (scene == nil ? 0 : working)
        let room = memory.bytes - output
        let tiled = size.max() > limit || width * height > min(PictureWindows.atOnce, room / inputsPerPixel)
        let drawing = inputsPerPixel + (tiled ? working : 0)
        let coarse = PictureWindows.halved(size, by: halvings)
        let standing = try tiled ? memory.admit(width: coarse.x, height: coarse.y, bytesPerPixel: ForegroundWindows.bytesPerPixel) : 0
        func windows(gathering: Bool) throws(RenderingError) -> [PictureWindows.Window] {
            let reach = try foreground.reach(size: size, halved: halvings, gathering: gathering, beforeScene: scene != nil, keepingCoverage: false)
            let pixels = max(0, room - standing) / (gathering ? reading : drawing)
            let side = min(PictureWindows.side, limit, max(Int(Double(pixels).squareRoot()), pixels / size.min()))
            return try PictureWindows(over: size, reading: reach, side: side).windows()
        }
        let draws = try tiled ? windows(gathering: false) : PictureWindows(dividing: size, above: .max) { .whole }.windows()
        let gathers = try tiled ? windows(gathering: true) : []
        func peak(_ windows: [PictureWindows.Window], perPixel: Int) -> Int128 { windows.lazy.map { window in Int128(window.size.x) * Int128(window.size.y) * Int128(perPixel) }.max() ?? 0 }
        let grant = try await memory.reserve(Int128(output) + Int128(standing) + max(peak(draws, perPixel: drawing), peak(gathers, perPixel: reading)))
        defer { extendLifetime(grant) }
        let parts =
            try !tiled
            ? nil
            : ForegroundWindows(size: size, halved: halvings, keepingCoverage: false) { extent, format throws(RenderingError) in
                try queue.makeTexture(width: extent.x, height: extent.y, pixelFormat: format)
            }
        let whole = try size.max() <= limit ? queue.makeTexture(width: size.x, height: size.y) : nil
        let mask = matte.bounds == picture.bounds ? nil : matte.image().placed(in: picture.bounds, fit: .stretched)
        let backdrop = scene.flatMap { scene in scene.bounds == picture.bounds ? nil : scene.image().placed(in: picture.bounds, fit: .covering) }
        @Sendable func area(_ region: MTLRegion) -> CGRect { picture.bounds.selecting(CGRect(x: region.origin.x, y: region.origin.y, width: region.size.width, height: region.size.height)) }
        @Sendable func read(_ picture: RasterRevision, aligned: CIImage? = nil, in extent: CGRect, role: ColorRole = .working) async throws(RenderingError) -> any MTLTexture {
            let texture = try queue.makeTexture(width: Int(extent.width), height: Int(extent.height), role: role)
            try await queue.render(aligned ?? picture.rendered(in: extent), to: texture, bounds: extent, holding: grant) { destination throws(RenderingError) in
                try queue.colorContract.configureDestination(destination, for: role)
            }
            return texture
        }
        @Sendable func inputs(in extent: CGRect) async throws(RenderingError) -> (any MTLTexture, any MTLTexture) {
            try RenderingError.checkCancellation()
            return (try await read(picture, in: extent), try await read(matte, aligned: mask, in: extent, role: .mask))
        }
        try await gathers.async.forEach { window async throws(RenderingError) in
            let (source, coverage) = try await inputs(in: area(window.drawn))
            try RenderingError.checkCancellation()
            _ = try await queue.ring.submit { graph throws(RenderingError) in
                graph.retain(object: grant)
                try parts?.gather(foreground, of: source, matte: coverage, over: window, into: &graph)
            }.completion()
        }
        @Sendable func draw(_ window: PictureWindows.Window) async throws(RenderingError) -> CIImage? {
            let drawn = area(window.drawn)
            let (source, coverage) = try await inputs(in: drawn)
            let behind: (any MTLTexture)? =
                switch scene {
                case let scene?: try await read(scene, aligned: backdrop, in: drawn)
                case nil: nil
                }
            try RenderingError.checkCancellation()
            let output = try tiled ? queue.makeTexture(width: window.size.x, height: window.size.y) : RenderingError.require(whole, or: .unmet(.requiredInput))
            _ = try await queue.ring.submit { graph throws(RenderingError) in
                graph.retain(object: grant)
                switch parts {
                case let parts?:
                    try parts.draw(foreground, of: source, matte: coverage, before: behind, from: window.origin, to: output, into: &graph)
                    try graph.encode(whole.map { whole in [Pass.copy(from: output, region: window.shown, to: whole, at: window.place)] } ?? [])
                case nil: try graph.encode(foreground.plan(of: source, matte: coverage, before: behind, into: [behind == nil ? .cutout : .composed: output]))
                }
            }.completion()
            switch whole {
            case .some: return nil
            case nil:
                let shown = area(MTLRegion(origin: window.place, size: window.shown.size))
                let image = try queue.picture(rendered: output).image().transformed(by: CGAffineTransform(translationX: drawn.minX, y: drawn.minY))
                let held = try await queue.createCGImage(from: image, bounds: shown, within: memory, holding: grant)
                return CIImage(cgImage: held).transformed(by: CGAffineTransform(translationX: shown.minX, y: shown.minY))
            }
        }
        let regions = try await RenderingError.bridging(as: RenderingError.renderFailed) { try await Array(draws.async.compactMap(draw)) }
        try RenderingError.checkCancellation()
        let result = try whole.map { texture throws(RenderingError) in
            try queue.picture(rendered: texture).image().transformed(by: CGAffineTransform(translationX: picture.bounds.minX, y: picture.bounds.minY))
        }
        return try picture.replacing(with: result ?? CIImage.composite(regions[...]))
    }
}
