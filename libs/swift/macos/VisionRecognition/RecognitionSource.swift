public import CoreGraphics
public import CoreImage
public import CoreMedia
public import CoreVideo
internal import Encoding
public import Foundation
public import ImageIO
internal import MemberwiseInit
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public enum RecognitionSource: Sendable {
    public struct Output<Request: VisionRequest>: Sendable where Request.Result: Sendable {
        public let request: Request
        public let observations: Request.Result
        public let imageSpace: ImageSpace
        public let orientation: CGImagePropertyOrientation

        public var imageSize: CGSize { imageSpace.size }

        public init(request: Request, observations: Request.Result, imageSize: CGSize, orientation: CGImagePropertyOrientation, regionOfInterest: NormalizedRect? = nil) {
            self.request = request
            self.observations = observations
            imageSpace = ImageSpace(size: imageSize, region: regionOfInterest ?? request.imageRegion)
            self.orientation = orientation
        }
    }

    case image(CGImage)
    case coreImage(CIImage)
    case pixels(CVReadOnlyPixelBuffer)
    case sample(CMReadySampleBuffer<CVReadOnlyPixelBuffer>)
    case data(Data, frameIndex: Int? = nil)
    case file(URL, frameIndex: Int? = nil)
}

extension RecognitionSource {
    @concurrent public func perform<each Request: VisionRequest>(
        _ request: repeat each Request, orientation: CGImagePropertyOrientation? = nil
    ) async throws(RecognitionError) -> (repeat Output<each Request>) where repeat (each Request).Result: Sendable {
        try await withImage(orientation: orientation) { handler, size, applied in
            let inputs = (repeat (request: each request, region: (each request).imageRegion))
            let observations = try await handler.perform(repeat each request)
            return (repeat Output<each Request>(request: (each inputs).request, observations: each observations, imageSize: size, orientation: applied, regionOfInterest: (each inputs).region))
        }
    }

    public func withImage<Value: ~Copyable>(
        orientation: CGImagePropertyOrientation? = nil, _ operation: (ImageRequestHandler, CGSize, CGImagePropertyOrientation) async throws(any Error) -> Value
    ) async throws(RecognitionError) -> Value {
        let frame = try await prepared(orientation: orientation)
        defer { extendLifetime(frame.owner) }
        return try await RecognitionError.catching {
            try Task.checkCancellation()
            let value = try await operation(frame.handler, frame.size.oriented(frame.orientation), frame.orientation)
            try Task.checkCancellation()
            return value
        }
    }

    @concurrent private func prepared(
        orientation: CGImagePropertyOrientation?
    ) async throws(RecognitionError) -> (handler: ImageRequestHandler, size: CGSize, orientation: CGImagePropertyOrientation, owner: Self) {
        func applied(_ properties: @autoclosure () -> [String: Any]?) -> CGImagePropertyOrientation {
            orientation ?? (properties()?[kCGImagePropertyOrientation as String] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        }
        func decode(_ source: CGImageSource?, at frameIndex: Int?) throws(RecognitionError) -> (image: CGImage, orientation: CGImagePropertyOrientation) {
            let source = try RecognitionError.require(source, or: .decodeFailed(nil))
            let count = CGImageSourceGetCount(source)
            try RecognitionError.require(count > 0, .decodeFailed(CGImageSourceGetStatus(source)))
            let index = frameIndex ?? CGImageSourceGetPrimaryImageIndex(source)
            try RecognitionError.require((0..<count).contains(index), .decodeFailed(frameIndex == nil ? CGImageSourceGetStatus(source) : nil))
            try RecognitionError.require(!Task.isCancelled, .cancelled)
            let image = try RecognitionError.require(CGImageSourceCreateImageAtIndex(source, index, nil), or: .decodeFailed(CGImageSourceGetStatusAtIndex(source, index)))
            try RecognitionError.require(!Task.isCancelled, .cancelled)
            return (image, applied(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]))
        }
        try RecognitionError.require(!Task.isCancelled, .cancelled)
        let untagged = applied(nil)
        let (image, direction): (CGImage, CGImagePropertyOrientation)
        switch self {
        case .image(let still): (image, direction) = (still, untagged)
        case .data(let data, let index): (image, direction) = try decode(CGImageSourceCreateWithData(data as CFData, nil), at: index)
        case .file(let file, let index): (image, direction) = try decode(CGImageSourceCreateWithURL(file as CFURL, nil), at: index)
        case .coreImage(let image):
            let extent = image.extent
            try RecognitionError.require(extent.hasFiniteBounds && !extent.isEmpty, .init(VisionError.invalidImage(String(describing: extent))))
            let frame = extent.origin == .zero ? image : image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            let direction = applied(image.properties)
            return (ImageRequestHandler(frame, orientation: direction), extent.size, direction, .coreImage(frame))
        case .pixels(let pixels): return (pixels.withUnsafeBuffer { ImageRequestHandler($0, orientation: untagged) }, CGSize(pixels.size), untagged, self)
        case .sample(let sample): return (sample.withUnsafeSampleBuffer { ImageRequestHandler($0, orientation: untagged) }, CGSize(sample.content.size), untagged, self)
        }
        return (ImageRequestHandler(image, orientation: direction), CGSize(width: image.width, height: image.height), direction, .image(image))
    }
}

extension RecognitionSource.Output where Request.Result: Sequence {
    func project<Value>(_ transform: (Request.Result.Element) throws(any Error) -> Value) throws(RecognitionError) -> [Value] {
        try RecognitionError.catching {
            try Task.checkCancellation()
            let values = try observations.map(transform)
            try Task.checkCancellation()
            return values
        }
    }
}

public struct RecognitionQuad: Encodable, Hashable, Sendable {
    public let upperLeft: CGPoint
    public let upperRight: CGPoint
    public let lowerLeft: CGPoint
    public let lowerRight: CGPoint
}

@MemberwiseInit(.public) public struct ImageSpace: Hashable, Sendable {
    public let size: CGSize
    @Init(default: NormalizedRect.fullImage) public let region: NormalizedRect

    public func point(_ corner: NormalizedPoint) -> CGPoint? {
        let point = corner.toImageCoordinates(from: region, imageSize: size, origin: .upperLeft)
        return point.x.isFinite && point.y.isFinite ? point : nil
    }

    public func normalizedPoint(_ point: CGPoint) -> NormalizedPoint? {
        let corner = NormalizedPoint(imagePoint: point, in: size, normalizedTo: region.verticallyFlipped()).verticallyFlipped()
        return corner.x.isFinite && corner.y.isFinite ? corner : nil
    }

    public func bounds(_ content: some BoundingRegionProviding) -> CGRect? { bounds(content.boundingRegion.boundingBox) }

    public func bounds(_ box: NormalizedRect) -> CGRect? {
        let rect = box.toImageCoordinates(from: region, imageSize: size, origin: .upperLeft)
        return rect.hasFiniteBounds ? rect : nil
    }

    public func normalizedRect(_ rect: CGRect) -> NormalizedRect? {
        let box = NormalizedRect(imageRect: rect, in: size, normalizedTo: region.verticallyFlipped()).verticallyFlipped()
        return rect.hasFiniteBounds && box.cgRect.hasFiniteBounds ? box : nil
    }

    public func polygon(_ contour: NormalizedRegion) -> [CGPoint]? {
        let points = contour.points.compactMap(point)
        return points.count == contour.pointCount ? points : nil
    }

    public func quad(for range: Range<String.Index>, in candidate: RecognizedText) -> RecognitionQuad? { range.isEmpty ? nil : candidate.boundingBox(for: range).flatMap(quad) }

    public func quad(_ box: some QuadrilateralProviding) -> RecognitionQuad? {
        switch (point(box.topLeft), point(box.topRight), point(box.bottomLeft), point(box.bottomRight)) {
        case (let upperLeft?, let upperRight?, let lowerLeft?, let lowerRight?): RecognitionQuad(upperLeft: upperLeft, upperRight: upperRight, lowerLeft: lowerLeft, lowerRight: lowerRight)
        case (_, _, _, _): nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VisionRequest {
    fileprivate var imageRegion: NormalizedRect { (self as? any ImageProcessingRequest)?.regionOfInterest ?? .fullImage }

    @concurrent public func observations(in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil) async throws(RecognitionError) -> Result where Result: Sendable {
        try await source.withImage(orientation: orientation) { handler, _, _ in try await handler.perform(self) }
    }
}

extension CGRect { fileprivate var hasFiniteBounds: Bool { !isInfinite && width.isFinite && height.isFinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite } }

extension CGSize {
    fileprivate func oriented(_ orientation: CGImagePropertyOrientation) -> Self {
        switch orientation {
        case .left, .leftMirrored, .right, .rightMirrored: Self(width: height, height: width)
        case .up, .upMirrored, .down, .downMirrored: self
        }
    }
}
