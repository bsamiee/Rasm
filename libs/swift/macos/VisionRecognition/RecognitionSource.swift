public import CoreGraphics
public import CoreVideo
internal import Encoding
public import Foundation
public import ImageIO
internal import NaturalLanguage
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public enum RecognitionSource: Sendable {
    public struct Output<Request: VisionRequest>: Sendable where Request.Result: Sendable {
        public let request: Request
        public let observations: Request.Result
        public let imageSize: CGSize
        public let orientation: CGImagePropertyOrientation
    }

    case image(CGImage)
    case pixels(CVReadOnlyPixelBuffer)
    case data(Data)
    case file(URL)
}

extension RecognitionSource {
    @concurrent public func perform<each Request: VisionRequest>(
        _ request: repeat each Request, orientation: CGImagePropertyOrientation? = nil
    ) async throws(RecognitionError) -> (repeat Output<each Request>) where repeat (each Request).Result: Sendable {
        try await withImage(orientation: orientation) { handler, size, applied in
            let observations = try await handler.perform(repeat each request)
            return (repeat Output<each Request>(request: each request, observations: each observations, imageSize: size, orientation: applied))
        }
    }

    func withImage<Value>(
        orientation: CGImagePropertyOrientation?, _ operation: (ImageRequestHandler, CGSize, CGImagePropertyOrientation) async throws(any Error) -> Value
    ) async throws(RecognitionError) -> Value {
        try await RecognitionError.catching {
            try Task.checkCancellation()
            let selected = try input(orientation: orientation)
            defer { extendLifetime((self, selected.image)) }
            try Task.checkCancellation()
            let value = try await operation(selected.handler, selected.size.oriented(selected.orientation), selected.orientation)
            try Task.checkCancellation()
            return value
        }
    }

    static func primaryImage(in source: CGImageSource?, orientation: CGImagePropertyOrientation?) throws(RecognitionError) -> (image: CGImage, orientation: CGImagePropertyOrientation) {
        let source = try RecognitionError.require(source, or: .decodeFailed(nil))
        let index = CGImageSourceGetPrimaryImageIndex(source)
        try RecognitionError.require((0..<CGImageSourceGetCount(source)).contains(index), .decodeFailed(CGImageSourceGetStatus(source)))
        let image = try RecognitionError.require(CGImageSourceCreateImageAtIndex(source, index, nil), or: .decodeFailed(CGImageSourceGetStatusAtIndex(source, index)))
        func embedded() -> UInt32? { (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] as? UInt32 }
        return (image, orientation ?? embedded().flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up)
    }

    private func input(
        orientation stated: CGImagePropertyOrientation?
    ) throws(RecognitionError) -> (handler: ImageRequestHandler, size: CGSize, orientation: CGImagePropertyOrientation, image: CGImage?) {
        func still(_ selected: (image: CGImage, orientation: CGImagePropertyOrientation)) -> (handler: ImageRequestHandler, size: CGSize, orientation: CGImagePropertyOrientation, image: CGImage?) {
            let (image, orientation) = selected
            return (ImageRequestHandler(image, orientation: orientation), CGSize(width: image.width, height: image.height), orientation, image)
        }
        let orientation = stated ?? .up
        return switch self {
        case .image(let image): still((image, orientation))
        case .pixels(let pixels): (pixels.withUnsafeBuffer { ImageRequestHandler($0, orientation: orientation) }, CGSize(pixels.size), orientation, nil)
        case .data(let data): try still(Self.primaryImage(in: CGImageSourceCreateWithData(data as CFData, nil), orientation: stated))
        case .file(let file): try still(Self.primaryImage(in: CGImageSourceCreateWithURL(file as CFURL, nil), orientation: stated))
        }
    }
}

extension RecognitionSource.Output where Request: TextRecognitionRequest {
    var space: ImageSpace { ImageSpace(size: imageSize, region: request.regionOfInterest) }

    func project<Observation, Value>(candidates: Int, detectsData: Bool = false, _ transform: (Observation, TextProjection) throws(any Error) -> Value) throws(RecognitionError) -> [Value]
    where Request.Result == [Observation] {
        let projection = TextProjection(space: space, candidates: RecognizedTextObservation.candidateCount(candidates), detectsData: detectsData, tokenizer: NLTokenizer(unit: .word))
        return try RecognitionError.catching {
            try Task.checkCancellation()
            let values = try observations.map { try transform($0, projection) }
            try Task.checkCancellation()
            return values
        }
    }
}

struct ImageSpace {
    let size: CGSize
    let region: NormalizedRect

    func bounds(_ content: some BoundingRegionProviding) -> CGRect? {
        let rect = content.boundingRegion.boundingBox.toImageCoordinates(from: region, imageSize: size, origin: .upperLeft)
        return rect.minX.isFinite && rect.minY.isFinite && rect.width.isFinite && rect.height.isFinite ? rect : nil
    }

    func quad(_ box: some QuadrilateralProviding) -> RecognitionQuad? {
        func point(_ corner: NormalizedPoint) -> CGPoint? {
            let point = corner.toImageCoordinates(from: region, imageSize: size, origin: .upperLeft)
            return point.x.isFinite && point.y.isFinite ? point : nil
        }
        return switch (point(box.topLeft), point(box.topRight), point(box.bottomLeft), point(box.bottomRight)) {
        case (let upperLeft?, let upperRight?, let lowerLeft?, let lowerRight?): RecognitionQuad(upperLeft: upperLeft, upperRight: upperRight, lowerLeft: lowerLeft, lowerRight: lowerRight)
        case (_, _, _, _): nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VisionRequest {
    @concurrent public func observations(in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil) async throws(RecognitionError) -> Result where Result: Sendable {
        try await source.perform(self, orientation: orientation).observations
    }
}

extension CGSize {
    fileprivate func oriented(_ orientation: CGImagePropertyOrientation) -> Self {
        switch orientation {
        case .left, .leftMirrored, .right, .rightMirrored: Self(width: height, height: width)
        case .up, .upMirrored, .down, .downMirrored: self
        }
    }
}
