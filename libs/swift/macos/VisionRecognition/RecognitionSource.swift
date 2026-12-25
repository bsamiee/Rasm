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
        let (size, orientation) = try properties(orientation: stated)
        let handler =
            switch self {
            case .image(let image): ImageRequestHandler(image, orientation: orientation)
            case .pixels(let pixels): pixels.withUnsafeBuffer { buffer in ImageRequestHandler(buffer, orientation: orientation) }
            case .data(let data): ImageRequestHandler(data, orientation: orientation)
            case .file(let file): ImageRequestHandler(file, orientation: orientation)
            }
        let observations = try await RecognitionError.catching {
            try Task.checkCancellation()
            return try await handler.perform(request)
        }
        return (observations, ImageSpace(size: size, orientation: orientation, region: request.regionOfInterest))
    }

    private func properties(orientation stated: CGImagePropertyOrientation?) throws(RecognitionError) -> (size: CGSize, orientation: CGImagePropertyOrientation) {
        switch self {
        case .image(let image): (CGSize(width: image.width, height: image.height), stated ?? .up)
        case .pixels(let pixels): (CGSize(width: pixels.size.width, height: pixels.size.height), stated ?? .up)
        case .data(let data): try Self.properties(of: CGImageSourceCreateWithData(data as CFData, nil), orientation: stated)
        case .file(let file): try Self.properties(of: CGImageSourceCreateWithURL(file as CFURL, nil), orientation: stated)
        }
    }

    private static func properties(of source: CGImageSource?, orientation stated: CGImagePropertyOrientation?) throws(RecognitionError) -> (size: CGSize, orientation: CGImagePropertyOrientation) {
        let fields = source.flatMap { source in CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any] }
        let embedded = (fields?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:))
        return switch (fields?[kCGImagePropertyPixelWidth] as? Int, fields?[kCGImagePropertyPixelHeight] as? Int) {
        case (let width?, let height?): (CGSize(width: width, height: height), stated ?? embedded ?? .up)
        case (nil, _), (_, nil): throw .vision(VisionError.invalidImage("Image properties cannot be read") as NSError)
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
        let corners = [box.topLeft, box.topRight, box.bottomLeft, box.bottomRight].map { corner in corner.toImageCoordinates(from: region, imageSize: size, origin: .upperLeft) }
        return corners.allSatisfy { corner in corner.x.isFinite && corner.y.isFinite }
            ? RecognitionQuad(upperLeft: corners[0], upperRight: corners[1], lowerLeft: corners[2], lowerRight: corners[3]) : nil
    }

    func bounds(_ content: some BoundingRegionProviding) -> CGRect? {
        let rect = content.boundingRegion.boundingBox.toImageCoordinates(from: region, imageSize: size, origin: .upperLeft)
        return [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) ? rect : nil
    }
}
