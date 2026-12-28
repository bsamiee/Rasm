public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import CoreVideo
internal import Foundation
public import ImagingLayout
public import Rendering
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
        case let (seen, parts)? where !parts.isEmpty:
            let mask = try RenderingError.bridging(as: refusal) { try seen.generateScaledMask(for: parts, scaledToImageFrom: handler) }
            let gray = CIFilter.colorMatrix()
            gray.inputImage = CIImage(cvPixelBuffer: mask, options: [.colorSpace: NSNull()])
            let red = CIVector(x: 1, y: 0, z: 0, w: 0)
            (gray.rVector, gray.gVector, gray.bVector) = (red, red, red)
            switch gray.outputImage {
            case let image?: return try RasterRevision(image.stretched(over: bounds), layout: BitmapLayout(.byte, isGray: true), colorSpace: CGColorSpace(name: CGColorSpace.linearGray))
            case nil: throw .renderFailed(nil)
            }
        default: return nil
        }
    }
}

extension Renderer {
    public func cutout(of picture: RasterRevision, by matte: RasterRevision, parting foreground: imaging_foreground = .standard) async throws(RenderingError) -> RasterRevision {
        let shape = try matte.edited { image in image.stretched(over: picture.bounds) }
        let mask = try await imageContext().picture(of: shape, role: .mask).texture
        return try await edited(picture) { source, queue throws(RenderingError) in
            let output = try queue.makeTexture(width: source.texture.width, height: source.texture.height)
            return (try queue.picture(rendered: output), [.plan(foreground.plan(of: source.texture, matte: mask, into: output))])
        }
    }
}

extension CIImage {
    fileprivate func stretched(over bounds: CGRect) -> CIImage {
        let turn = CGAffineTransform(translationX: -extent.minX, y: -extent.minY).concatenating(CGAffineTransform(scaleX: bounds.width / extent.width, y: bounds.height / extent.height))
        return clampedToExtent().transformed(by: turn.concatenating(CGAffineTransform(translationX: bounds.minX, y: bounds.minY))).cropped(to: bounds)
    }
}
