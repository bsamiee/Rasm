internal import Algorithms
internal import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import Dispatch
internal import Foundation
public import Rendering
internal import Synchronization
@unsafe @preconcurrency internal import VideoToolbox

// --- [TYPES] ---------------------------------------------------------------------------

private final class Answer: Sendable {
    let failure = Mutex<NSError?>(nil)
    let ended = DispatchSemaphore(value: 0)
}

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
        let schedule = FrameSchedule(depth: 1, limit: limit * regions.count, access: .process)
        let enlarged = try await schedule.run(on: .global(qos: .userInitiated)) { [self] () throws(RenderingError) -> CIImage in
            let processor = VTFrameProcessor()
            try RenderingError.bridging(as: RenderingError.renderFailed) { try processor.startSession(configuration: configuration) }
            defer { processor.endSession() }
            let format = Self.deepest(of: configuration.supportedPixelFormats)
            let tiles = try regions.map { region throws(RenderingError) in
                let tile = try buffer(width: configuration.frameWidth, height: configuration.frameHeight, format: format, attributes: configuration.sourcePixelBufferAttributes)
                let destination = CIRenderDestination(pixelBuffer: tile)
                destination.colorSpace = CGColorSpace(name: CGColorSpace.displayP3)
                _ = try RenderingError.bridging(as: RenderingError.renderFailed) { try context.startTask(toRender: source, from: region, to: destination, at: .zero).waitUntilCompleted() }
                return try feathered(enlarged(tile, of: region, format: format, by: processor, configuration), of: region)
            }
            return tiles.reduce(CIImage.empty()) { canvas, tile in tile.composited(over: canvas) }
        }
        return enlarged.transformed(by: CGAffineTransform(translationX: bounds.minX * CGFloat(factor), y: bounds.minY * CGFloat(factor)))
    }

    static func deepest(of formats: [OSType]) -> OSType {
        func depth(_ format: OSType) -> Int {
            switch CVPixelFormatDescription.Registry.shared[CVPixelFormatType(rawValue: format)]?.planeConfiguration {
            case .nonPlanar(let pixels)?: pixels.bitsPerComponent ?? 0
            case .planar(let planes)?: planes.lazy.compactMap(\.bitsPerComponent).min() ?? 0
            case nil: 0
            @unknown default: 0
            }
        }
        return formats.max { first, second in depth(first) < depth(second) } ?? kCVPixelFormatType_64RGBAHalf
    }

    private func starts(over length: Int, by side: Int) -> [Int] { length <= side ? [0] : Array(stride(from: 0, to: length - side, by: side - overlap)) + [length - side] }

    private func enlarged(
        _ source: CVPixelBuffer, of region: CGRect, format: OSType, by processor: VTFrameProcessor, _ configuration: VTSuperResolutionScalerConfiguration
    ) throws(RenderingError) -> CIImage {
        let target = try buffer(width: configuration.frameWidth * factor, height: configuration.frameHeight * factor, format: format, attributes: configuration.destinationPixelBufferAttributes)
        switch (VTFrameProcessorFrame(buffer: source, presentationTimeStamp: .zero), VTFrameProcessorFrame(buffer: target, presentationTimeStamp: .zero)) {
        case (let input?, let output?):
            switch VTSuperResolutionScalerParameters(sourceFrame: input, previousFrame: nil, previousOutputFrame: nil, opticalFlow: nil, submissionMode: .random, destinationFrame: output) {
            case let parameters?: try process(parameters, by: processor)
            case nil: throw .unmet(.parameters)
            }
        default: throw .unmet(.parameters)
        }
        return CIImage(cvPixelBuffer: target, options: [.colorSpace: CGColorSpace(name: CGColorSpace.displayP3).map { space in space as Any } ?? NSNull()]).transformed(
            by: CGAffineTransform(translationX: region.minX * CGFloat(factor), y: region.minY * CGFloat(factor)))
    }

    private func process(_ parameters: VTSuperResolutionScalerParameters, by processor: VTFrameProcessor) throws(RenderingError) {
        let answer = Answer()
        processor.process(parameters: parameters) { _, error in
            answer.failure.withLock { held in held = error as NSError? }
            answer.ended.signal()
        }
        answer.ended.wait()
        switch answer.failure.withLock(\.self) {
        case let failure?: throw .renderFailed(failure)
        case nil: ()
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
