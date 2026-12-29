internal import Algorithms
internal import Concurrency
internal import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import Dispatch
internal import Foundation
public import Rendering
@unsafe @preconcurrency internal import VideoToolbox

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageUpscaler: Sendable {
    public enum Model: Equatable, Sendable {
        case missing
        case downloading(Float)
        case ready
    }

    private static let largestTile = 1_920

    public static var factors: [Int] { VTSuperResolutionScalerConfiguration.isSupported ? VTSuperResolutionScalerConfiguration.supportedScaleFactors : [] }

    public let factor: Int
    public let overlap: Int
    public let limit: Duration

    public init(factor: Int, overlap: Int = 64, limit: Duration = .seconds(20)) throws(RenderingError) {
        try RenderingError.require(Self.factors.contains(factor) && (0...(Self.largestTile / 4)).contains(overlap) && limit > .zero, .parameters)
        self.factor = factor
        self.overlap = overlap
        self.limit = limit
    }

    // --- [MODEL]

    public var model: Model {
        get throws(RenderingError) {
            let configuration = try configuration(width: Self.largestTile, height: Self.largestTile)
            return switch configuration.configurationModelStatus {
            case .ready: .ready
            case .downloading: .downloading(configuration.configurationModelPercentageAvailable)
            default: .missing
            }
        }
    }

    @concurrent public func prepare() async throws(RenderingError) {
        let configuration = try configuration(width: Self.largestTile, height: Self.largestTile)
        switch configuration.configurationModelStatus {
        case .ready: ()
        default: try await RenderingError.bridging(as: RenderingError.renderFailed) { try await configuration.downloadConfigurationModel() }
        }
    }

    private func configuration(width: Int, height: Int) throws(RenderingError) -> VTSuperResolutionScalerConfiguration {
        let configuration = VTSuperResolutionScalerConfiguration(
            frameWidth: width, frameHeight: height, scaleFactor: factor, inputType: .image, usePrecomputedFlow: false, qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision)
        return switch configuration {
        case let configuration?: configuration
        case nil: throw .unmet(.capacity(max(width, height), limit: Self.largestTile))
        }
    }

    // --- [ENLARGING]

    @concurrent public func upscale(_ image: CIImage, using context: CIContext? = nil, within memory: PixelBudget = .memory) async throws(RenderingError) -> CIImage {
        let (bounds, width, height) = try image.extent.finitePixelExtent()
        try memory.admit(width: width, height: height, bytesPerPixel: MemoryLayout<SIMD4<Float16>>.size * factor * factor)
        let side = (width: min(width, Self.largestTile), height: min(height, Self.largestTile))
        let configuration = try configuration(width: side.width, height: side.height)
        try RenderingError.require(configuration.configurationModelStatus == .ready, .requiredInput)
        let regions = product(starts(over: height, by: side.height), starts(over: width, by: side.width)).map { y, x in CGRect(x: x, y: y, width: side.width, height: side.height) }
        let source = image.transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        let context = context ?? ImagingContextCache.displayP3
        let schedule = FrameSchedule(depth: 1, limit: limit, access: .process)
        let queue = DispatchQueue.global(qos: .userInitiated)
        nonisolated(unsafe) let processor = VTFrameProcessor()
        try await schedule.run(on: queue) { () throws(RenderingError) in
            try RenderingError.bridging(as: RenderingError.renderFailed) { try unsafe processor.startSession(configuration: configuration) }
        }
        defer { queue.async { unsafe processor.endSession() } }
        let (format, space) = (Self.deepest(of: configuration.supportedPixelFormats), CGColorSpace(name: CGColorSpace.displayP3))
        let tiles = try await regions.concurrentMap(maxConcurrent: 1) { [self] region async throws(RenderingError) -> CIImage in
            nonisolated(unsafe) let input = try buffer(width: side.width, height: side.height, format: format, attributes: configuration.sourcePixelBufferAttributes)
            let output = try buffer(width: side.width * factor, height: side.height * factor, format: format, attributes: configuration.destinationPixelBufferAttributes)
            try await schedule.run(on: queue) { () throws(RenderingError) in
                let destination = unsafe CIRenderDestination(pixelBuffer: input)
                destination.colorSpace = space
                _ = try RenderingError.bridging(as: RenderingError.renderFailed) { try context.startTask(toRender: source, from: region, to: destination, at: .zero).waitUntilCompleted() }
            }
            let parameters = try unsafe request(from: input, into: output)
            try await schedule.value { (answer: @escaping @Sendable (Result<Void, RenderingError>) -> Void) in
                unsafe processor.process(parameters: parameters) { _, error in
                    let failure: RenderingError? = error.map { failure in .renderFailed(failure as NSError) }
                    answer(failure.map(Result.failure) ?? .success(()))
                }
            }
            let tile = CIImage(cvPixelBuffer: output, options: [.colorSpace: space.map { space in space as Any } ?? NSNull()])
            return feathered(tile.transformed(by: CGAffineTransform(translationX: region.minX * CGFloat(factor), y: region.minY * CGFloat(factor))), of: region)
        }
        let enlarged = tiles.reduce(CIImage.empty()) { canvas, tile in tile.composited(over: canvas) }
        return enlarged.transformed(by: CGAffineTransform(translationX: bounds.minX * CGFloat(factor), y: bounds.minY * CGFloat(factor)))
    }

    static func deepest(of formats: [OSType]) -> OSType {
        let rows = formats.lazy.map { format -> (format: OSType, depth: Int) in
            let description = CVPixelFormatDescriptionCreateWithPixelFormatType(nil, format) as? [CFString: Any]
            let depth = description?[kCVPixelFormatBitsPerComponent] as? Int
            let planes = description?[kCVPixelFormatPlanes] as? [[CFString: Any]]
            return (format, depth ?? planes?.compactMap { $0[kCVPixelFormatBitsPerComponent] as? Int }.min() ?? 0)
        }
        return rows.max { first, second in first.depth < second.depth }?.format ?? kCVPixelFormatType_64RGBAHalf
    }

    private func starts(over length: Int, by side: Int) -> [Int] { length <= side ? [0] : Array(stride(from: 0, to: length - side, by: side - overlap)) + [length - side] }

    private func request(from input: CVPixelBuffer, into output: CVPixelBuffer) throws(RenderingError) -> VTSuperResolutionScalerParameters {
        let frames = (VTFrameProcessorFrame(buffer: input, presentationTimeStamp: .zero), VTFrameProcessorFrame(buffer: output, presentationTimeStamp: .zero))
        let parameters: VTSuperResolutionScalerParameters? =
            switch frames {
            case (let input?, let output?):
                VTSuperResolutionScalerParameters(sourceFrame: input, previousFrame: nil, previousOutputFrame: nil, opticalFlow: nil, submissionMode: .random, destinationFrame: output)
            default: nil
            }
        return switch parameters {
        case let parameters?: parameters
        case nil: throw .unmet(.parameters)
        }
    }

    private func buffer(width: Int, height: Int, format: OSType, attributes: [String: any Sendable]) throws(RenderingError) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = unsafe CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attributes as CFDictionary, &buffer)
        return switch (status, buffer) {
        case (kCVReturnSuccess, let buffer?): buffer
        default: throw .unavailable(.texture(width: width, height: height))
        }
    }

    private func feathered(_ tile: CIImage, of region: CGRect) -> CIImage {
        let scale = CGFloat(factor)
        let frame = CGRect(x: region.minX * scale, y: region.minY * scale, width: region.width * scale, height: region.height * scale)
        let reach = CGFloat(overlap) * scale
        let edges = [(isInner: region.minX > 0, end: CGPoint(x: frame.minX + reach, y: frame.minY)), (isInner: region.minY > 0, end: CGPoint(x: frame.minX, y: frame.minY + reach))]
        return edges.filter { edge in edge.isInner && reach > 0 }.reduce(tile) { shown, edge in
            let ramp = CIFilter.linearGradient()
            ramp.point0 = frame.origin
            ramp.point1 = edge.end
            ramp.color0 = .black
            ramp.color1 = .white
            let blend = CIFilter.blendWithMask()
            blend.inputImage = shown
            blend.backgroundImage = CIImage(color: .clear).cropped(to: frame)
            blend.maskImage = ramp.outputImage
            return blend.outputImage?.cropped(to: frame) ?? shown
        }
    }
}
