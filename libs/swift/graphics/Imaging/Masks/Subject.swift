internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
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
        of subject: PictureSubject = .foreground, at place: CGPoint? = nil, longestSide: Int = 4_096, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> RasterRevision? {
        let refusal: (NSError) -> RenderingError = { error in Task.isCancelled ? .cancelled : .renderFailed(error) }
        let handler = try await ImageRequestHandler(preview(longestSide: longestSide, layout: layout.covering(.sdr), within: memory))
        let seen = try await RenderingError.bridging(as: refusal) {
            switch subject {
            case .foreground: try await handler.perform(GenerateForegroundInstanceMaskRequest())
            case .people: try await handler.perform(GeneratePersonInstanceMaskRequest())
            }
        }
        let point = place.map { place in NormalizedPoint(x: (place.x - bounds.minX) / bounds.width, y: (place.y - bounds.minY) / bounds.height) }
        switch seen.map({ seen in (seen, point.map(seen.instanceAtPoint)?.intersection(seen.allInstances) ?? seen.allInstances) }) {
        case (let seen, let parts)? where !parts.isEmpty:
            let mask = try RenderingError.bridging(as: refusal) { try seen.generateScaledMask(for: parts, scaledToImageFrom: handler) }
            let gray = CIFilter.colorMatrix()
            gray.inputImage = CIImage(cvPixelBuffer: mask, options: [.colorSpace: NSNull()])
            let red = CIVector(x: 1, y: 0, z: 0, w: 0)
            (gray.rVector, gray.gVector, gray.bVector) = (red, red, red)
            switch gray.outputImage {
            case let image?: return try RasterRevision(image.placed(in: bounds, fit: .stretched), layout: BitmapLayout(.byte, isGray: true), colorSpace: CGColorSpace(name: CGColorSpace.linearGray))
            case nil: throw .renderFailed(nil)
            }
        default: return nil
        }
    }
}

extension Renderer {
    public func cutout(
        of picture: RasterRevision, by matte: RasterRevision, before scene: RasterRevision? = nil, parting foreground: imaging_foreground = .hair, longestSide: Int = PictureWindows.side / 2
    ) async throws(RenderingError) -> RasterRevision {
        let queue = try imageContext(color: PixelContract(keeping: picture.layout))
        let size = SIMD2(Int(picture.bounds.width), Int(picture.bounds.height))
        let halvings = PictureWindows.halvings(of: size, fitting: longestSide)
        func windows(gathering: Bool) throws(RenderingError) -> PictureWindows {
            try PictureWindows(dividing: size) { () throws(RenderingError) in
                try foreground.reach(size: size, halved: halvings, gathering: gathering, beforeScene: scene != nil, keepingCoverage: false)
            }
        }
        let draws = try windows(gathering: false)
        let parts =
            try draws.isWhole
            ? nil
            : ForegroundWindows(size: size, halved: halvings, keepingCoverage: false) { extent, format throws(RenderingError) in
                try queue.makeTexture(width: extent.x, height: extent.y, pixelFormat: format)
            }
        let mask = matte.image().placed(in: picture.bounds, fit: .stretched)
        let backdrop = scene?.image().placed(in: picture.bounds, fit: .covering)
        func area(_ region: MTLRegion) -> CGRect {
            CGRect(
                x: picture.bounds.minX + CGFloat(region.origin.x), y: picture.bounds.maxY - CGFloat(region.origin.y + region.size.height), width: CGFloat(region.size.width),
                height: CGFloat(region.size.height))
        }
        func draw(_ window: PictureWindows.Window, gathering: Bool) async throws(RenderingError) -> CIImage {
            let bounds = area(window.drawn)
            func read(_ image: CIImage, role: ColorRole = .working) async throws(RenderingError) -> any MTLTexture {
                let texture = try queue.makeTexture(width: window.size.x, height: window.size.y, role: role)
                try await queue.render(image, to: texture, bounds: bounds, role: role)
                return texture
            }
            let source = try await read(picture.image(in: bounds))
            let coverage = try await read(mask, role: .mask)
            switch (parts, gathering) {
            case (let parts?, true):
                _ = try await queue.ring.submit { graph throws(RenderingError) in try parts.gather(foreground, of: source, matte: coverage, over: window, into: &graph) }.completion()
                return .empty()
            default:
                let behind: (any MTLTexture)? =
                    switch backdrop {
                    case let backdrop?: try await read(backdrop)
                    case nil: nil
                    }
                let output = try queue.makeTexture(width: window.size.x, height: window.size.y)
                _ = try await queue.ring.submit { graph throws(RenderingError) in
                    switch parts {
                    case let parts?: try parts.draw(foreground, of: source, matte: coverage, before: behind, from: window.origin, to: output, into: &graph)
                    case nil:
                        let role: imaging_foreground_role = behind == nil ? .cutout : .composed
                        try graph.encode(foreground.plan(of: source, matte: coverage, before: behind, into: [role: output]))
                    }
                }.completion()
                let image = try queue.picture(rendered: output).image().transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
                return image.cropped(to: area(MTLRegion(origin: window.place, size: window.shown.size)))
            }
        }
        let samples = try parts == nil ? [] : windows(gathering: true).windows()
        try await samples.async.forEach { window async throws(RenderingError) in _ = try await draw(window, gathering: true) }
        var result = CIImage.empty()
        try await draws.windows().async.forEach { window async throws(RenderingError) in result = try await draw(window, gathering: false).composited(over: result) }
        return try picture.edited { _ in result }
    }
}
