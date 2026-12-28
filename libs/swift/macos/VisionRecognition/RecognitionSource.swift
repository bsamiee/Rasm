public import CoreGraphics
public import CoreVideo
internal import Encoding
public import Foundation
internal import ImageIO
internal import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public enum RecognitionSource: Sendable {
    case image(CGImage)
    case pixels(CVReadOnlyPixelBuffer)
    case data(Data)
    case file(URL)
}

extension RecognitionSource {
    func recognize<Request: TextRecognitionRequest>(
        _ request: Request, orientation stated: CGImagePropertyOrientation?
    ) async throws(RecognitionError) -> (observations: Request.Result, space: ImageSpace) {
        try await RecognitionError.catching {
            try Task.checkCancellation()
            defer { extendLifetime(self) }
            let orientation = stated ?? .up
            let (handler, size, applied): (ImageRequestHandler, CGSize, CGImagePropertyOrientation) =
                switch self {
                case .image(let image): Self.input(image, orientation: orientation)
                case .pixels(let pixels):
                    (pixels.withUnsafeBuffer { ImageRequestHandler($0, orientation: orientation) }, CGSize(width: pixels.size.width, height: pixels.size.height), orientation)
                case .data(let data): try Self.primaryImage(in: CGImageSourceCreateWithData(data as CFData, nil), orientation: stated)
                case .file(let file): try Self.primaryImage(in: CGImageSourceCreateWithURL(file as CFURL, nil), orientation: stated)
                }
            let observations = try await handler.perform(request)
            try Task.checkCancellation()
            return (observations, ImageSpace(size: size, orientation: applied, region: request.regionOfInterest))
        }
    }

    private static func input(_ image: CGImage, orientation: CGImagePropertyOrientation) -> (ImageRequestHandler, CGSize, CGImagePropertyOrientation) {
        (ImageRequestHandler(image, orientation: orientation), CGSize(width: image.width, height: image.height), orientation)
    }

    private static func primaryImage(in source: CGImageSource?, orientation: CGImagePropertyOrientation?) throws(VisionError) -> (ImageRequestHandler, CGSize, CGImagePropertyOrientation) {
        let primary = source.flatMap { source in
            let index = CGImageSourceGetPrimaryImageIndex(source)
            return CGImageSourceCreateImageAtIndex(source, index, nil).map { image in
                let applied = orientation
                    ?? ((CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:))
                    ?? .up
                return input(image, orientation: applied)
            }
        }
        return switch primary {
        case let primary?: primary
        case nil: throw .invalidImage("Cannot decode the primary image")
        }
    }
}

struct ImageSpace {
    let size: CGSize
    let region: NormalizedRect

    init(size: CGSize, orientation: CGImagePropertyOrientation, region: NormalizedRect) {
        self.region = region
        self.size =
            switch orientation {
            case .left, .leftMirrored, .right, .rightMirrored: CGSize(width: size.height, height: size.width)
            case .up, .upMirrored, .down, .downMirrored: size
            }
    }

    func quad(_ box: some QuadrilateralProviding) -> RecognitionQuad? {
        func point(_ corner: NormalizedPoint) -> CGPoint? {
            let point = corner.toImageCoordinates(from: region, imageSize: size, origin: .upperLeft)
            return point.x.isFinite && point.y.isFinite ? point : nil
        }
        return switch (point(box.topLeft), point(box.topRight), point(box.bottomLeft), point(box.bottomRight)) {
        case (let upperLeft?, let upperRight?, let lowerLeft?, let lowerRight?): RecognitionQuad(upperLeft: upperLeft, upperRight: upperRight, lowerLeft: lowerLeft, lowerRight: lowerRight)
        default: nil
        }
    }

    func bounds(_ content: some BoundingRegionProviding) -> CGRect? {
        let rect = content.boundingRegion.boundingBox.toImageCoordinates(from: region, imageSize: size, origin: .upperLeft)
        return rect.minX.isFinite && rect.minY.isFinite && rect.width.isFinite && rect.height.isFinite ? rect : nil
    }
}
