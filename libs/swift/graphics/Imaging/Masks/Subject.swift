internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import Encoding
internal import Foundation
public import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public enum PictureSubject: Sendable {
    case foreground
    case people
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RasterRevision {
    @concurrent public func matte(
        of subject: PictureSubject = .foreground, at topLeftPlace: CGPoint? = nil, longestSide: Int = 4_096, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> RasterRevision? {
        let refusal: (NSError) -> RenderingError = { error in Task.isCancelled ? .cancelled : .renderFailed(error) }
        let (input, width, height) = try image().fitted(longestSide: longestSide)
        let grant = try await memory.reserve(memory.admit(width: width, height: height, bytesPerPixel: layout.bytesPerPixel))
        defer { extendLifetime(grant) }
        let handler = ImageRequestHandler(input)
        let seen = try await RenderingError.bridging(as: refusal) {
            switch subject {
            case .foreground: try await handler.perform(GenerateForegroundInstanceMaskRequest())
            case .people: try await handler.perform(GeneratePersonInstanceMaskRequest())
            }
        }
        let isInside = topLeftPlace.map { place in CGRect(origin: .zero, size: bounds.size).contains(place) } ?? true
        let point = topLeftPlace.map { place in NormalizedPoint(imagePoint: place, in: bounds.size).verticallyFlipped() }
        let found = isInside ? seen.map { seen in (seen: seen, parts: point.map(seen.instanceAtPoint)?.intersection(seen.allInstances) ?? seen.allInstances) } : nil
        return try found.flatMap { found throws(RenderingError) in
            let mask = try found.parts.isEmpty ? nil : RenderingError.bridging(as: refusal) { try found.seen.generateScaledMask(for: found.parts, scaledToImageFrom: handler) }
            return try mask.map { mask throws(RenderingError) in try coverage(of: CIImage(cvPixelBuffer: mask, options: [.colorSpace: NSNull()])) }
        }
    }

    private func coverage(of mask: CIImage) throws(RenderingError) -> RasterRevision {
        let (gray, red) = (CIFilter.colorMatrix(), CIVector(x: 1, y: 0, z: 0, w: 0))
        (gray.inputImage, gray.rVector, gray.gVector, gray.bVector) = (mask, red, red, red)
        let image = try RenderingError.require(gray.outputImage, or: .renderFailed(nil)).placed(in: bounds, fit: .stretched)
        return try RasterRevision(image, layout: BitmapLayout(.byte, isGray: true), colorSpace: CGColorSpace(name: CGColorSpace.linearGray))
    }
}

extension Renderer {
    public func cutout(
        of picture: RasterRevision, by matte: RasterRevision, before scene: RasterRevision? = nil, parting foreground: imaging_foreground = .hair, longestSide: Int = PictureWindows.side / 2,
        within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> RasterRevision {
        let queue = try imageContext(color: PixelContract(keeping: picture.layout))
        let (_, width, height) = try picture.bounds.finitePixelExtent()
        let size = SIMD2(width, height)
        let working = queue.colorContract.workingLayout.bytesPerPixel
        let output = try memory.admit(width: width, height: height, bytesPerPixel: working)
        let limit = device.maximumTexture2DExtent
        try RenderingError.require(longestSide > 0, .parameters)
        let halvings = PictureWindows.halvings(of: size, fitting: min(longestSide, limit))
        let maskBytes = queue.colorContract.pixelFormat(for: .mask).layout.block.bytes
        let reading = working + maskBytes
        let drawing = reading + working * (scene == nil ? 1 : 2)
        let room = memory.bytes - output
        let tiled = size.max() > limit || width * height > min(PictureWindows.atOnce, room / drawing)
        let coarse = ((size &- 1) &>> SIMD2(repeating: halvings)) &+ 1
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
        let whole = try size.max() <= device.maximumTexture2DExtent ? queue.makeTexture(width: size.x, height: size.y) : nil
        let mask = matte.image().placed(in: picture.bounds, fit: .stretched)
        let backdrop = scene?.image().placed(in: picture.bounds, fit: .covering)
        func area(_ region: MTLRegion) -> CGRect {
            CGRect(
                x: picture.bounds.minX + CGFloat(region.origin.x), y: picture.bounds.maxY - CGFloat(region.origin.y + region.size.height), width: CGFloat(region.size.width),
                height: CGFloat(region.size.height))
        }
        func read(_ image: CIImage, in window: PictureWindows.Window, role: ColorRole = .working) async throws(RenderingError) -> any MTLTexture {
            let texture = try queue.makeTexture(width: window.size.x, height: window.size.y, role: role)
            try await queue.render(image, to: texture, bounds: area(window.drawn), role: role)
            return texture
        }
        func inputs(_ window: PictureWindows.Window) async throws(RenderingError) -> (any MTLTexture, any MTLTexture) {
            (try await read(picture.rendered(in: area(window.drawn)), in: window), try await read(mask, in: window, role: .mask))
        }
        try await gathers.async.forEach { window async throws(RenderingError) in
            let (source, coverage) = try await inputs(window)
            _ = try await queue.ring.submit { graph throws(RenderingError) in try parts?.gather(foreground, of: source, matte: coverage, over: window, into: &graph) }.completion()
        }
        func readback(_ output: any MTLTexture, in window: PictureWindows.Window) async throws(RenderingError) -> CIImage {
            let drawn = area(window.drawn)
            let shown = area(MTLRegion(origin: window.place, size: window.shown.size))
            let image = try queue.picture(rendered: output).image().transformed(by: CGAffineTransform(translationX: drawn.minX, y: drawn.minY))
            let held = try await queue.createCGImage(from: image, bounds: shown, within: memory, holding: grant)
            return CIImage(cgImage: held).transformed(by: CGAffineTransform(translationX: shown.minX, y: shown.minY))
        }
        var regions: [CIImage] = []
        try await draws.async.forEach { window async throws(RenderingError) in
            let (source, coverage) = try await inputs(window)
            let behind: (any MTLTexture)? =
                switch backdrop {
                case let backdrop?: try await read(backdrop, in: window)
                case nil: nil
                }
            let output = try queue.makeTexture(width: window.size.x, height: window.size.y)
            _ = try await queue.ring.submit { graph throws(RenderingError) in
                switch parts {
                case let parts?: try parts.draw(foreground, of: source, matte: coverage, before: behind, from: window.origin, to: output, into: &graph)
                case nil: try graph.encode(foreground.plan(of: source, matte: coverage, before: behind, into: [behind == nil ? .cutout : .composed: output]))
                }
                try graph.encode(whole.map { whole in [Pass.copy(from: output, region: window.shown, to: whole, at: window.place)] } ?? [])
            }.completion()
            let tile = whole == nil ? try await readback(output, in: window) : nil
            tile.map { tile in regions.append(tile) }
        }
        let result = try whole.map { whole throws(RenderingError) in
            try queue.picture(rendered: whole).image().transformed(by: CGAffineTransform(translationX: picture.bounds.minX, y: picture.bounds.minY))
        }
        return try picture.edited { _ in result ?? CIImage.composite(regions[...]) }
    }
}
